//! Published standalone Core updates over the existing authenticated broker.
//! Old peers need no new RPC: a terminal bootstraps the checksum-pinned package.
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    time::Duration,
};
use texo_proto::{
    SessionKind,
    broker::{Request, Response},
    remote::RemoteInfo,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

fn base() -> &'static str {
    static BASE: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| {
        crate::update_base::normalize(option_env!("TEXO_CORE_UPDATE_BASE"), "https://dl.usetexo.com/core/")
    });
    &BASE
}
const BOOTSTRAP: &str = "echo Install the new public build from GitHub Releases or source >&2\nexit 1\n";

/// A terminal host cleans up its process group when the foreground exits.
/// Start the verified restart helper in a fresh session, with no PTY handles.
pub fn launch(script: &Path, args: &[String]) -> Result<()> {
    use std::os::unix::process::CommandExt;
    use std::process::{Command, Stdio};
    let root = texo_proto::paths::root().canonicalize()?;
    let script = script.canonicalize()?;
    ensure!(
        script.starts_with(root.join("updates"))
            && script.file_name().is_some_and(|s| s == "finish.sh")
            && args.len() == 8,
        "Invalid Core background update task path or arguments"
    );
    ensure!(
        Path::new(&args[0]).canonicalize()? == root && hex(&args[2], 40, 40),
        "Invalid Core background update target"
    );
    let log = std::fs::File::create(script.with_file_name("finish.log"))?;
    let mut command = Command::new("/bin/sh");
    command
        .arg(&script)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::from(log.try_clone()?))
        .stderr(Stdio::from(log));
    unsafe {
        command.pre_exec(|| {
            rustix::process::setsid()
                .map(|_| ())
                .map_err(std::io::Error::from)
        });
    }
    command.spawn().context("Failed to start Core background restart helper")?;
    Ok(())
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Release {
    platform: String,
    arch: String,
    build: String,
    version: String,
    version_code: u64,
    bytes: u64,
    file: String,
    url: String,
    sha256: String,
}
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Manifest {
    schema_version: u32,
    releases: HashMap<String, Release>,
}
fn hex(value: &str, min: usize, max: usize) -> bool {
    (min..=max).contains(&value.len())
        && value
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}
impl Manifest {
    fn validate(&self) -> Result<()> {
        ensure!(
            self.schema_version == 1 && !self.releases.is_empty() && self.releases.len() <= 4,
            "Unsupported Core update manifest version"
        );
        for (key, r) in &self.releases {
            ensure!(
                matches!(r.platform.as_str(), "linux" | "macos")
                    && matches!(r.arch.as_str(), "arm64" | "x86_64"),
                "Unsupported Core update platform"
            );
            ensure!(
                key == &format!("{}-{}", r.platform, r.arch)
                    && hex(&r.build, 40, 40)
                    && hex(&r.version, 7, 40)
                    && r.build.starts_with(&r.version)
                    && hex(&r.sha256, 64, 64)
                    && r.version_code > 0
                    && r.version_code <= 4_000_000_000
                    && (1..=536_870_912).contains(&r.bytes),
                "Invalid Core update manifest"
            );
            ensure!(
                r.file == format!("texo-core-{}-{}-{}.tar.gz", r.version, r.platform, r.arch)
                    && r.url == format!("{}releases/{}", base(), r.file),
                "Invalid Core update package source or filename"
            );
        }
        Ok(())
    }
    fn records(&self) -> String {
        let mut rows: Vec<_> = self
            .releases
            .iter()
            .map(|(key, r)| {
                format!(
                    "{key} {} {} {} {} {}",
                    r.sha256, r.bytes, r.file, r.version, r.build
                )
            })
            .collect();
        rows.sort();
        rows.join("\n")
    }
}
async fn manifest() -> Result<Manifest> {
    let client = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(15))
        .build()?;
    let mut response = client
        .get(format!("{}latest.json", base()))
        .header("Cache-Control", "no-cache")
        .send()
        .await?
        .error_for_status()?;
    let mut bytes = Vec::new();
    while let Some(chunk) =
        tokio::time::timeout(Duration::from_secs(30), response.chunk()).await??
    {
        ensure!(bytes.len() + chunk.len() <= 64 * 1024, "Core update manifest is too large");
        bytes.extend(chunk);
    }
    let value: Manifest = serde_json::from_slice(&bytes)?;
    value.validate()?;
    Ok(value)
}

fn verified_build(info: &RemoteInfo, root: &str, build: &str) -> Result<()> {
    ensure!(
        Path::new(&info.texo_home) == Path::new(root)
            && hex(&info.build, 7, 40)
            && build.starts_with(&info.build)
            && info
                .broker_build
                .as_ref()
                .is_some_and(|v| hex(v, 7, 40) && build.starts_with(v)),
        "Remote Core executable or broker version has not been verified"
    );
    Ok(())
}

fn update_root(info: &RemoteInfo) -> Result<&str> {
    let root = &info.texo_home;
    ensure!(
        Path::new(root).is_absolute() && Path::new(&info.home).is_absolute(),
        "Remote host did not report a valid installation path"
    );
    ensure!(
        !root.chars().any(char::is_control) && !info.home.chars().any(char::is_control),
        "Remote installation path contains control characters"
    );
    ensure!(
        info.texo_bin
            .as_ref()
            .is_some_and(|p| Path::new(p).is_absolute() && !p.contains(".app/")),
        "Target is not a standalone Core"
    );
    Ok(root)
}

fn update_request(
    info: &RemoteInfo,
    records: String,
    job: &str,
    parent: Option<texo_proto::SessionId>,
) -> Result<(Request, PathBuf)> {
    let root = update_root(info)?;
    let receipt = Path::new(root).join("updates").join(format!("{job}.json"));
    Ok((
        Request::CreateSession {
            kind: SessionKind::Terminal {
                command: vec![
                    "/bin/sh".into(),
                    "-c".into(),
                    BOOTSTRAP.into(),
                    "texo-core-update".into(),
                    records,
                    root.into(),
                    receipt.to_string_lossy().into(),
                    info.build.clone(),
                    info.broker_build.clone().unwrap_or_default(),
                    base().into(),
                ],
                cwd: PathBuf::from(&info.home),
                env: Default::default(),
                login: false,
                tmux: false,
            },
            title: Some("Update standalone Core".into()),
            parent,
        },
        receipt,
    ))
}

pub async fn remote_update(name: &str, parent: Option<texo_proto::SessionId>) -> Result<()> {
    let mut local = crate::client::Client::connect().await?;
    let Response::Remotes { remotes } = local.request(Request::ListRemotes).await? else {
        bail!("Invalid remote manifest");
    };
    let remote = remotes
        .into_iter()
        .find(|r| r.spec.name == name)
        .context("Remote machine not found")?;
    let host = remote
        .spec
        .host
        .strip_prefix("relay:")
        .context("Remote standalone Core updates require a signed-in account connection; use remote install for SSH connections")?;
    let info = crate::relay_client::info(host).await?;
    let root = update_root(&info)?;
    let manifest = manifest().await?;
    let job = format!("core-{:016x}", rand::random::<u64>());
    let (request, receipt) = update_request(&info, manifest.records(), &job, parent.clone())?;
    let mut client = crate::client::Client::connect_remote(name).await?;
    let Response::Session { session } = client.request_update_bootstrap(request).await? else {
        bail!("Failed to create remote Core update task");
    };
    println!("→ {name}: downloading the published Core for the remote platform; reconnecting after verification…");
    let id = session.id.to_string();
    ensure!(
        session.parent == parent,
        "Parent relationship of update session {id} is unverified; query the original session for the unknown result, do not replay"
    );
    println!("  Update session {id}; receipt {}", receipt.display());
    let progress = async {
        if let Ok(mut stream) = crate::attach::connect_via_remote(name, &id).await {
            let mut pending = Vec::new();
            let mut bytes = [0; 65536];
            let mut out = tokio::io::stdout();
            loop {
                let n = stream.read(&mut bytes).await?;
                if n == 0 {
                    break;
                }
                pending.extend_from_slice(&bytes[..n]);
                let mut used = 0;
                while let Some((frame, n)) =
                    texo_proto::attach::HostFrame::decode(&pending[used..])?
                {
                    used += n;
                    match frame {
                        texo_proto::attach::HostFrame::Output(b)
                        | texo_proto::attach::HostFrame::Restore(b)
                        | texo_proto::attach::HostFrame::History(b) => {
                            out.write_all(&b).await?;
                            out.flush().await?;
                        }
                        // The detached installer and persisted receipt outlive this PTY.
                        texo_proto::attach::HostFrame::Exited { code } => {
                            ensure!(code == 0, "Installer failed ({code}); remote update is incomplete");
                            return Ok::<_, anyhow::Error>(());
                        }
                        _ => {}
                    }
                }
                pending.drain(..used);
            }
        }
        Ok::<_, anyhow::Error>(())
    };
    let completion = async {
        let mut url = reqwest::Url::parse("https://local/fsread")?;
        url.query_pairs_mut()
            .append_pair("path", &receipt.to_string_lossy());
        let path = format!("{}?{}", url.path(), url.query().unwrap_or(""));
        let deadline = tokio::time::Instant::now() + Duration::from_secs(1900);
        let mut last_phase = String::new();
        while tokio::time::Instant::now() < deadline {
            let read = tokio::time::timeout(
                Duration::from_secs(25),
                crate::relay_client::request(host, &path),
            )
            .await;
            if let Ok(Ok((200, bytes))) = read {
                let value: serde_json::Value = serde_json::from_slice(&bytes)?;
                if let Some(text) = value["text"].as_str() {
                    let value: serde_json::Value = serde_json::from_str(text)?;
                    let phase = value["status"].as_str().unwrap_or("");
                    if phase != last_phase {
                        println!(
                            "→ {name}：{}",
                            match phase {
                                "downloading" => "Downloading and verifying",
                                "installing" => "Installing",
                                "restarting" => "Installation complete; reconnecting for verification",
                                "succeeded" => "Verifying the running version",
                                "failed" => "Update failed",
                                _ => "Updating",
                            }
                        );
                        last_phase = phase.into();
                    }
                    if phase == "failed" {
                        bail!(
                            "Remote Core update failed: {}; log: {}",
                            value["error"].as_str().unwrap_or("Check the target update log"),
                            value["log"].as_str().unwrap_or("updates/")
                        );
                    }
                    if phase == "succeeded" {
                        let key = value["platform"].as_str().context("Update receipt has no platform")?;
                        let release = manifest
                            .releases
                            .get(key)
                            .context("Update platform is not in this manifest")?;
                        ensure!(
                            value["build"] == release.build,
                            "Update receipt version is not in this manifest"
                        );
                        let live = crate::relay_client::info(host).await?;
                        verified_build(&live, root, &release.build)?;
                        println!(
                            "✓ Standalone Core on {name} updated to {}; executable and broker verified",
                            live.build
                        );
                        return Ok(());
                    }
                }
            }
            tokio::time::sleep(Duration::from_secs(2)).await;
        }
        bail!(
            "Update task started, but reconnection verification is pending; do not reinstall; see {}",
            receipt.display()
        )
    };
    let result = crate::mac_update::complete_while_streaming(progress, completion).await;
    let cleanup = async {
        if let Ok(mut client) = crate::client::Client::connect_remote(name).await {
            // Keep the installer if verification timed out: it may still be applying.
            if result.is_ok()
                || result.as_ref().err().is_some_and(|e| {
                    e.to_string().starts_with("Remote Core update failed")
                        || e.to_string().starts_with("Installer failed")
                        || e.to_string().starts_with("远端 Core 更新失败")
                        || e.to_string().starts_with("安装器失败")
                })
            {
                let _ = client
                    .request(Request::CloseSession {
                        session: session.id,
                    })
                    .await;
            }
        }
    };
    // A stale broker tunnel must not keep the button spinning after the direct
    // receipt and live versions have already established the update result.
    let _ = tokio::time::timeout(Duration::from_secs(3), cleanup).await;
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture() -> Manifest {
        let r = Release {
            platform: "linux".into(),
            arch: "x86_64".into(),
            build: "a".repeat(40),
            version: "aaaaaaa".into(),
            version_code: 1,
            bytes: 100,
            file: "texo-core-aaaaaaa-linux-x86_64.tar.gz".into(),
            url: format!("{}releases/texo-core-aaaaaaa-linux-x86_64.tar.gz", base()),
            sha256: "b".repeat(64),
        };
        Manifest {
            schema_version: 1,
            releases: HashMap::from([("linux-x86_64".into(), r)]),
        }
    }
    #[test]
    fn real_publisher_manifest_passes_and_legacy_names_fail_explicitly() {
        let published = include_str!("../../../test-fixtures/core-manifest.json")
            .replace("https://updates.example.org/core/", base());
        let mut manifest: Manifest = serde_json::from_str(&published).unwrap();
        manifest.validate().unwrap();
        let row = manifest.releases.get_mut("linux-x86_64").unwrap();
        row.file = row.file.replace("texo-core-", "ctx-core-");
        row.url = row.url.replace("texo-core-", "ctx-core-");
        assert_eq!(
            manifest.validate().unwrap_err().to_string(),
            "Invalid Core update package source or filename"
        );
    }
    #[test]
    fn only_pinned_core_packages_from_the_release_origin_are_accepted() {
        fixture().validate().unwrap();
        for field in ["url", "file", "build", "version", "sha256", "arch"] {
            let mut m = fixture();
            let r = m.releases.get_mut("linux-x86_64").unwrap();
            match field {
                "url" => r.url = "https://example.com/core.tar.gz".into(),
                "file" => r.file = "../../texo".into(),
                "build" => r.build = "z".repeat(40),
                "version" => r.version = "ccccccc".into(),
                "sha256" => r.sha256 = "no".into(),
                _ => r.arch = "arm64".into(),
            };
            assert!(m.validate().is_err(), "{field}");
        }
    }
    #[test]
    fn manifest_records_pin_every_platform_without_shell_code() {
        let m = fixture();
        m.validate().unwrap();
        let text = m.records();
        assert_eq!(text.lines().count(), 1);
        assert_eq!(text.split_whitespace().count(), 6);
    }

    #[test]
    fn old_and_new_info_prepare_updates_in_the_reported_remote_root() {
        for (fields, expected_root, expected_cwd) in [
            (
                serde_json::json!({"home": "/home/user", "ctx_home": "/srv/.ctx-core"}),
                "/srv/.ctx-core",
                "/home/user",
            ),
            (
                serde_json::json!({"home": "/home/user", "texo_home": "/srv/.texo-core"}),
                "/srv/.texo-core",
                "/home/user",
            ),
        ] {
            let mut wire = serde_json::json!({
                "ctx_bin": "/srv/.ctx-core/bin/ctx", "broker_socket": "/s",
                "build": "aaaaaaa", "broker_build": "aaaaaaa"
            });
            wire.as_object_mut()
                .unwrap()
                .extend(fields.as_object().unwrap().clone());
            let info: RemoteInfo = serde_json::from_value(wire).unwrap();
            let parent = Some(texo_proto::SessionId::from_raw("local/parent"));
            let (request, receipt) = update_request(
                &info,
                "pinned records".into(),
                "core-0123456789abcdef",
                parent.clone(),
            )
            .unwrap();
            assert_eq!(
                receipt,
                Path::new(expected_root).join("updates/core-0123456789abcdef.json")
            );
            let Request::CreateSession {
                kind: SessionKind::Terminal { command, cwd, .. },
                parent: actual_parent,
                ..
            } = request
            else {
                panic!("not an update terminal")
            };
            assert_eq!(actual_parent, parent);
            assert_eq!(cwd, Path::new(expected_cwd));
            assert_eq!(command[4], "pinned records");
            assert_eq!(command[5], expected_root);
            assert_eq!(Path::new(&command[6]), receipt);
            assert_eq!(&command[7..], &["aaaaaaa", "aaaaaaa", base()]);
            verified_build(&info, expected_root, &"a".repeat(40)).unwrap();
            assert!(verified_build(&info, "/different-root", &"a".repeat(40)).is_err());
        }
    }

    #[test]
    fn malformed_update_paths_fail_without_falling_back_to_another_root() {
        for (home, root) in [
            ("", "/srv/.texo-core"),
            ("relative", "/srv/.texo-core"),
            ("/home/user\n", "/srv/.texo-core"),
            ("/home/user", ""),
            ("/home/user", "relative"),
            ("/home/user", "/srv/.texo\n"),
            ("relative", "/srv/.texo"),
        ] {
            let info: RemoteInfo = serde_json::from_value(serde_json::json!({
                "home": home, "texo_home": root, "texo_bin": "/srv/bin/texo",
                "broker_socket": "/s", "build": "aaaaaaa"
            }))
            .unwrap();
            let error = update_request(&info, String::new(), "core-test", None)
                .unwrap_err()
                .to_string();
            assert!(error.contains("Remote") && error.contains("path"), "{error}");
        }
    }

    #[test]
    fn new_info_still_uses_the_new_binary_and_rejects_missing_or_app_binaries() {
        let mut info: RemoteInfo = serde_json::from_value(serde_json::json!({
            "home": "/home/user", "texo_home": "/srv/.texo-core",
            "texo_bin": "/srv/.texo-core/bin/texo", "broker_socket": "/s", "build": "aaaaaaa"
        }))
        .unwrap();
        assert_eq!(info.texo_bin.as_deref(), Some("/srv/.texo-core/bin/texo"));
        update_request(&info, String::new(), "core-test", None).unwrap();
        for bin in [
            None,
            Some("relative"),
            Some("/Applications/Texo.app/Contents/MacOS/texo"),
        ] {
            info.texo_bin = bin.map(str::to_string);
            assert_eq!(
                update_request(&info, String::new(), "core-test", None)
                    .unwrap_err()
                    .to_string(),
                "Target is not a standalone Core"
            );
        }
    }

    #[test]
    fn live_binary_and_broker_must_both_match_the_selected_release_and_root() {
        let mut info: RemoteInfo=serde_json::from_value(serde_json::json!({"home":"/home/user","texo_home":"/home/user/.texo-core","broker_socket":"/s","build":"aaaaaaa","broker_build":"bbbbbbb"})).unwrap();
        assert!(verified_build(&info, "/home/user/.texo-core", &"a".repeat(40)).is_err());
        info.broker_build = Some("aaaaaaa".into());
        verified_build(&info, "/home/user/.texo-core", &"a".repeat(40)).unwrap();
        assert!(verified_build(&info, "/wrong-root", &"a".repeat(40)).is_err());
    }
}
