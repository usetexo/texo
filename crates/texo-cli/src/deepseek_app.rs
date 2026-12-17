//!
//!
//!

use std::path::{Path, PathBuf};
use std::process::Stdio;

use crate::acp_app::{DEEPSEEK, Launch};

pub(crate) const NPM_PACKAGE: &str = "@deepseek-ai/dsh";
const MIN_VERSION: &str = "0.1.5-rc.3";

const NODE_VERSION: &str = "22.23.3";

const NODE_MIRRORS: &[&str] = &["https://nodejs.org/dist", "https://npmmirror.com/mirrors/node"];
const NPM_MIRROR: &str = "https://registry.npmmirror.com";

pub async fn run(initial: Option<String>, io: crate::panel_host::Io) -> anyhow::Result<()> {
    let launch = locate_dsh()
        .await
        .map(|dsh| {
            let mut path = path_with(Path::new(&dsh).parent());
            if dsh == managed_dsh() {
                path = path_with_os(&managed_node_bin(), path);
            }
            Launch {
                argv: vec![dsh.display().to_string(), "--profile".into(), "acp".into()],
                env: vec![("PATH".into(), path)],
            }
        })
        .ok_or_else(|| {
            "DeepSeek Harness (dsh) is not installed on this machine. Click Install in the panel,\
             run texo agent-tools install deepseek, or set TEXO_DSH_BIN to your installation."
                .to_string()
        });
    crate::acp_app::run(&DEEPSEEK, launch, initial, None, io).await
}

///
async fn locate_dsh() -> Option<PathBuf> {
    if let Ok(bin) = std::env::var("TEXO_DSH_BIN")
        && !bin.trim().is_empty()
    {
        return Some(PathBuf::from(bin));
    }
    if let Some(dsh) = find_in_path("dsh") {
        return Some(dsh);
    }
    if let Some(dsh) = managed_install() {
        return Some(dsh);
    }
    login_shell_lookup().await
}


pub(crate) fn managed_root() -> PathBuf {
    texo_proto::paths::root().join("deepseek")
}

pub(crate) fn managed_node_bin() -> PathBuf {
    managed_root().join("node").join("bin")
}

fn managed_dsh() -> PathBuf {
    managed_root().join("dsh").join("bin").join("dsh")
}

pub(crate) fn managed_install() -> Option<PathBuf> {
    (managed_dsh().is_file() && managed_node_bin().join("node").is_file()).then(managed_dsh)
}

///
pub(crate) fn install_script() -> Option<String> {
    let platform = node_platform()?;
    let name = format!("node-v{NODE_VERSION}-{platform}");
    let mirrors = NODE_MIRRORS.join(" ");
    let root = shell_quote(&managed_root().display().to_string());
    Some(format!(
        r#"set -e
root={root}
mkdir -p "$root" && cd "$root"
if [ ! -x node/bin/node ]; then
  echo "Node is missing; installing Node {NODE_VERSION} into $root/node"
  rm -rf node.part && mkdir node.part
  for base in {mirrors}; do
    echo "Downloading $base/v{NODE_VERSION}/{name}.tar.gz"
    if curl -fsSL --connect-timeout 15 --retry 2 -o node.part/SHASUMS256.txt "$base/v{NODE_VERSION}/SHASUMS256.txt" \
       && curl -fsSL --connect-timeout 15 --retry 2 -o node.part/{name}.tar.gz "$base/v{NODE_VERSION}/{name}.tar.gz"; then
      ok=1; break
    fi
  done
  [ -n "$ok" ] || {{ echo "Failed to download the Node package from all sources"; exit 1; }}
  (cd node.part && grep " {name}.tar.gz\$" SHASUMS256.txt > want \
    && if command -v shasum >/dev/null; then shasum -a 256 -c want; else sha256sum -c want; fi \
    && tar -xzf {name}.tar.gz)
  rm -rf node && mv node.part/{name} node && rm -rf node.part
fi
echo "Installing {NPM_PACKAGE} into $root/dsh"
{npm}
dsh/bin/dsh --version
"#,
        npm = npm_install_line("$root", &format!("'{NPM_PACKAGE}@>={MIN_VERSION}'")),
    ))
}

pub(crate) fn upgrade_script() -> String {
    let root = shell_quote(&managed_root().display().to_string());
    format!("set -e\nroot={root}\n{}", npm_install_line("$root", &format!("{NPM_PACKAGE}@latest")))
}

fn npm_install_line(root: &str, spec: &str) -> String {
    format!(
        r#"export PATH="{root}/node/bin:$PATH" NPM_CONFIG_UPDATE_NOTIFIER=false
npm install -g --prefix "{root}/dsh" --no-fund --no-audit --loglevel=error {spec} \
  || {{ echo "Default registry failed; retrying with {NPM_MIRROR}"; npm install -g --prefix "{root}/dsh" --no-fund --no-audit --loglevel=error --registry {NPM_MIRROR} {spec}; }}"#
    )
}

fn node_platform() -> Option<String> {
    let os = match std::env::consts::OS {
        "macos" => "darwin",
        "linux" => "linux",
        _ => return None,
    };
    let arch = match std::env::consts::ARCH {
        "aarch64" => "arm64",
        "x86_64" => "x64",
        _ => return None,
    };
    Some(format!("{os}-{arch}"))
}

fn shell_quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', r"'\''"))
}


///
fn path_with(dir: Option<&Path>) -> std::ffi::OsString {
    let base = std::env::var_os("PATH").unwrap_or_default();
    match dir.filter(|d| !d.as_os_str().is_empty()) {
        Some(dir) => path_with_os(dir, base),
        None => base,
    }
}

fn path_with_os(dir: &Path, base: std::ffi::OsString) -> std::ffi::OsString {
    let mut joined = std::ffi::OsString::from(dir);
    joined.push(":");
    joined.push(base);
    joined
}

async fn login_shell_lookup() -> Option<PathBuf> {
    let shell = texo_proto::login_shell();
    let probe = tokio::process::Command::new(&shell)
        .args(["-l", "-i", "-c", "command -v dsh"])
        .stdin(Stdio::null())
        .output();
    let out = tokio::time::timeout(std::time::Duration::from_secs(10), probe)
        .await
        .ok()?
        .ok()?;
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .map(str::trim)
        .find(|line| line.starts_with('/') && line.ends_with("/dsh"))
        .map(PathBuf::from)
}

fn find_in_path(name: &str) -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    std::env::split_paths(&path)
        .map(|dir| dir.join(name))
        .find(|candidate| candidate.is_file())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_install_is_pinned_past_the_version_without_acp() {
        let script = install_script().expect("mac/linux 上都有 Node 官方包");
        assert!(script.contains("'@deepseek-ai/dsh@>=0.1.5-rc.3'"), "{script}");
        assert!(script.contains(&format!("node-v{NODE_VERSION}-")), "{script}");
        assert!(script.trim_end().ends_with("dsh/bin/dsh --version"), "{script}");
    }

    #[test]
    fn the_upgrade_goes_through_the_private_node() {
        let script = upgrade_script();
        assert!(script.contains(r#"export PATH="$root/node/bin:$PATH""#), "{script}");
        assert!(script.contains("@deepseek-ai/dsh@latest"), "{script}");
    }
}
