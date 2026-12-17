//!
//!
//!

use std::collections::BTreeMap;
use std::ffi::OsString;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::process::Stdio;
use std::sync::Arc;

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, BufReader};

pub const PACKAGE: &str = "@minimax-ai/code";

const PRODUCT: &str = "minimax-code";
const UPDATE_OWNER: &str = "npm-prefix";
const RELEASES_DIR: &str = "releases";
const CURRENT_FILE: &str = "current";
const LOCK_DIR: &str = ".mcode-update.lock";
const INSTALL_FILE: &str = "install.json";
const LAYOUT_VERSION: u64 = 2;

pub fn install_root(binary: &Path) -> Option<PathBuf> {
    let bin = binary.parent()?;
    if bin.file_name().is_none_or(|name| name != "bin") {
        return None;
    }
    bin.parent().map(Path::to_path_buf)
}

#[derive(Clone, Debug)]
pub struct Install {
    pub root: PathBuf,
    pub registry: String,
    pub dist_tag: String,
    pub npm_executable: PathBuf,
    pub node_executable: PathBuf,
}

impl Install {
    pub fn releases_dir(&self) -> PathBuf {
        self.root.join(RELEASES_DIR)
    }

    pub fn current_file(&self) -> PathBuf {
        self.root.join(CURRENT_FILE)
    }

    fn lock_dir(&self) -> PathBuf {
        self.root.join(LOCK_DIR)
    }

    fn staging_dir(&self, version: &str) -> PathBuf {
        self.releases_dir().join(format!(".staging-{version}-{}-{}", std::process::id(), unique_suffix()))
    }

    ///
    pub fn npm_cli(&self) -> Option<PathBuf> {
        let bin = self.node_executable.parent()?;
        let root = bin.parent()?;
        let cli = root.join("lib/node_modules/npm/bin/npm-cli.js");
        cli.is_file().then_some(cli)
    }
}

///
pub fn detect(root: &Path) -> Result<Install> {
    let file = root.join(INSTALL_FILE);
    let raw = std::fs::read(&file).with_context(|| format!("MiniMax Code install metadata is missing: {}", file.display()))?;
    let meta: Value = serde_json::from_slice(&raw).with_context(|| format!("MiniMax Code install metadata is not valid JSON: {}", file.display()))?;

    let text = |key: &str| meta.get(key).and_then(Value::as_str).map(str::to_string);
    let number = |key: &str| meta.get(key).and_then(Value::as_u64);
    let expect = |key: &str, want: &str| -> Result<()> {
        match text(key) {
            Some(value) if value == want => Ok(()),
            Some(value) => bail!("MiniMax Code install metadata {key} is {value}, expected {want}"),
            None => bail!("MiniMax Code install metadata has no {key}"),
        }
    };
    expect("product", PRODUCT)?;
    expect("updateOwner", UPDATE_OWNER)?;
    expect("packageManager", "npm")?;
    expect("packageName", PACKAGE)?;
    expect("releasesDirectory", RELEASES_DIR)?;
    expect("currentFile", CURRENT_FILE)?;
    if number("schemaVersion") != Some(2) {
        bail!("MiniMax Code install metadata schemaVersion is not 2");
    }
    if number("layoutVersion") != Some(LAYOUT_VERSION) {
        bail!("MiniMax Code install metadata layoutVersion is not {LAYOUT_VERSION}");
    }

    let prefix = text("prefix").context("MiniMax Code install metadata has no prefix")?;
    if !same_path(Path::new(&prefix), root) {
        bail!("MiniMax Code install metadata prefix {prefix} does not match {}", root.display());
    }
    let registry = text("registry").context("MiniMax Code install metadata has no registry")?;
    let dist_tag = text("distTag").unwrap_or_else(|| "latest".to_string());

    let npm_executable = absolute(text("npmExecutable").context("MiniMax Code install metadata has no npmExecutable")?);
    let node_executable = absolute(text("nodeExecutable").context("MiniMax Code install metadata has no nodeExecutable")?);
    if !npm_executable.is_file() {
        bail!("MiniMax Code npm executable is missing: {}", npm_executable.display());
    }
    if !node_executable.is_file() {
        bail!("MiniMax Code node runtime is missing: {}", node_executable.display());
    }

    Ok(Install {
        root: root.to_path_buf(),
        registry,
        dist_tag,
        npm_executable,
        node_executable,
    })
}

fn absolute(path: String) -> PathBuf {
    let path = PathBuf::from(path);
    if path.is_absolute() { path } else { PathBuf::from("/").join(path) }
}

fn same_path(a: &Path, b: &Path) -> bool {
    let left = std::fs::canonicalize(a).unwrap_or_else(|_| a.to_path_buf());
    let right = std::fs::canonicalize(b).unwrap_or_else(|_| b.to_path_buf());
    left == right
}

#[derive(Clone, Debug, Default)]
pub struct RunContext {
    pub login_path: Option<OsString>,
    pub home: Option<PathBuf>,
}

#[derive(Clone, Debug)]
pub struct Outcome {
    pub version: String,
    pub release: String,
    pub previous: Option<String>,
}

pub type Installer = Arc<dyn Fn(&Path, &str) -> Pin<Box<dyn Future<Output = Result<()>> + Send>> + Send + Sync>;

pub async fn upgrade(install: &Install, version: &str, ctx: &RunContext) -> Result<Outcome> {
    let owned = install.clone();
    let owned_ctx = ctx.clone();
    let installer: Installer = Arc::new(move |staging: &Path, version: &str| {
        let install = owned.clone();
        let ctx = owned_ctx.clone();
        let staging = staging.to_path_buf();
        let version = version.to_string();
        Box::pin(async move { npm_install(&install, &staging, &version, &ctx).await })
    });
    upgrade_with(install, version, installer).await
}

pub async fn upgrade_with(install: &Install, version: &str, installer: Installer) -> Result<Outcome> {
    let _claim = Claim::acquire(&install.lock_dir())?;
    let staging = install.staging_dir(version);
    let result = upgrade_inner(install, version, &installer, &staging).await;
    if result.is_err() {
        let _ = std::fs::remove_dir_all(&staging);
    }
    result
}

async fn upgrade_inner(install: &Install, version: &str, installer: &Installer, staging: &Path) -> Result<Outcome> {
    let previous = std::fs::read_to_string(install.current_file())
        .ok()
        .map(|text| text.trim().to_string())
        .filter(|text| !text.is_empty());
    create_dir(staging)?;
    installer(staging, version).await?;

    let staged = StagedPackage::read(staging)?;
    if staged.version != version {
        bail!("MiniMax Code staged version mismatch: expected {version}, got {}", staged.version);
    }
    write_release_launchers(staging, &staged, &install.node_executable)?;

    let releases = install.releases_dir();
    create_dir(&releases)?;
    let target = pick_release_dir(&releases, version);
    std::fs::rename(staging, &target).with_context(|| format!("Cannot activate MiniMax Code release {}", target.display()))?;

    let activated = StagedPackage::read(&target)?;
    if activated.version != version {
        bail!("MiniMax Code activated version mismatch: expected {version}, got {}", activated.version);
    }
    write_install_metadata(install)?;
    ensure_root_shims(install)?;
    write_atomic(&install.current_file(), &format!("{version}\n"), 0o600)?;

    Ok(Outcome {
        version: version.to_string(),
        release: target.file_name().map(|name| name.to_string_lossy().to_string()).unwrap_or_else(|| version.to_string()),
        previous: previous.filter(|old| old != version),
    })
}

fn pick_release_dir(releases: &Path, version: &str) -> PathBuf {
    let direct = releases.join(version);
    if !direct.exists() {
        return direct;
    }
    releases.join(format!("{version}-repair-{}", unique_suffix()))
}

struct StagedPackage {
    version: String,
    entries: BTreeMap<String, PathBuf>,
}

impl StagedPackage {
    fn read(release: &Path) -> Result<StagedPackage> {
        let root = package_root(release);
        let file = root.join("package.json");
        let raw = std::fs::read(&file).with_context(|| format!("MiniMax Code package metadata is missing: {}", file.display()))?;
        let meta: Value = serde_json::from_slice(&raw).with_context(|| format!("MiniMax Code package metadata is not valid JSON: {}", file.display()))?;
        if meta.get("name").and_then(Value::as_str) != Some(PACKAGE) {
            bail!("MiniMax Code package metadata is not {PACKAGE}");
        }
        let version = meta.get("version").and_then(Value::as_str).context("MiniMax Code package metadata has no version")?.to_string();
        let bin = meta.get("bin").and_then(Value::as_object).context("MiniMax Code package metadata has no bin entries")?;
        let mut entries = BTreeMap::new();
        for (name, value) in bin {
            let Some(entry) = value.as_str() else { continue };
            entries.insert(name.clone(), root.join(entry.trim_start_matches("./")));
        }
        Ok(StagedPackage { version, entries })
    }
}

/// `<release>/lib/node_modules/@minimax-ai/code`.
fn package_root(release: &Path) -> PathBuf {
    let mut path = release.to_path_buf();
    for segment in ["lib", "node_modules"] {
        path = path.join(segment);
    }
    path.join(PACKAGE)
}

///
fn write_release_launchers(release: &Path, staged: &StagedPackage, node: &Path) -> Result<()> {
    for (name, launcher) in [("mcode", ".mcode-launcher"), ("mcode-tools", ".mcode-tools-launcher")] {
        let Some(entry) = staged.entries.get(name) else {
            bail!("MiniMax Code package has no {name} entry");
        };
        if !entry.is_file() {
            bail!("MiniMax Code {name} entry is missing: {}", entry.display());
        }
        let relative = relative_to(release, entry).with_context(|| format!("MiniMax Code {name} entry is outside the release: {}", entry.display()))?;
        let script = release_launcher(node, &relative);
        write_atomic(&release.join(launcher), &script, 0o700)?;
    }
    Ok(())
}

fn ensure_root_shims(install: &Install) -> Result<()> {
    for (name, launcher) in [("mcode", ".mcode-launcher"), ("mcode-tools", ".mcode-tools-launcher")] {
        let path = install.root.join("bin").join(name);
        let script = root_shim(launcher);
        let current = std::fs::read_to_string(&path).ok();
        if current.as_deref() == Some(script.as_str()) {
            continue;
        }
        write_atomic(&path, &script, 0o700)?;
    }
    Ok(())
}

fn write_install_metadata(install: &Install) -> Result<()> {
    let meta = json!({
        "schemaVersion": 2,
        "product": PRODUCT,
        "updateOwner": UPDATE_OWNER,
        "packageManager": "npm",
        "packageName": PACKAGE,
        "registry": install.registry,
        "distTag": install.dist_tag,
        "npmExecutable": install.npm_executable.display().to_string(),
        "nodeExecutable": install.node_executable.display().to_string(),
        "prefix": install.root.display().to_string(),
        "layoutVersion": LAYOUT_VERSION,
        "releasesDirectory": RELEASES_DIR,
        "currentFile": CURRENT_FILE,
    });
    let mut text = serde_json::to_string_pretty(&meta)?;
    text.push('\n');
    write_atomic(&install.root.join(INSTALL_FILE), &text, 0o600)
}

fn release_launcher(node: &Path, entry: &str) -> String {
    format!(
        "#!/bin/sh\nset -eu\nroot=$(CDPATH= cd -- \"$(dirname -- \"$0\")\" && pwd -P)\nnode={node}\nif [ ! -x \"$node\" ]; then\n  printf \"%s\\n\" \"MCode: Node runtime is missing: $node\" \"MCode: a system upgrade such as brew upgrade may have removed it.\" \"MCode: re-run the MCode installer to repair this installation.\" >&2\n  exit 127\nfi\nexec \"$node\" \"$root/{entry}\" \"$@\"\n",
        node = single_quote(&node.display().to_string()),
        entry = double_quote_escape(entry),
    )
}

fn root_shim(launcher: &str) -> String {
    format!(
        "#!/bin/sh\nset -eu\nroot=$(CDPATH= cd -- \"$(dirname -- \"$0\")/..\" && pwd -P)\nrelease=$(tr -d \"\\r\\n\" < \"$root/current\")\ncase \"$release\" in \"\"|*[!0-9A-Za-z._-]*) echo \"Invalid MCode current release pointer.\" >&2; exit 1;; esac\nexec \"$root/releases/$release/{launcher}\" \"$@\"\n",
        launcher = launcher,
    )
}

fn single_quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', "'\"'\"'"))
}

fn double_quote_escape(text: &str) -> String {
    text.replace('\\', "\\\\").replace('"', "\\\"").replace('$', "\\$").replace('`', "\\`")
}

fn relative_to(base: &Path, target: &Path) -> Option<String> {
    let base = std::fs::canonicalize(base).unwrap_or_else(|_| base.to_path_buf());
    let target = std::fs::canonicalize(target).unwrap_or_else(|_| target.to_path_buf());
    target.strip_prefix(&base).ok().map(|path| path.to_string_lossy().replace('\\', "/"))
}

///
async fn npm_install(install: &Install, staging: &Path, version: &str, ctx: &RunContext) -> Result<()> {
    let npm_cli = install
        .npm_cli()
        .with_context(|| format!("MiniMax Code npm CLI is missing next to {}", install.node_executable.display()))?;
    let mut command = tokio::process::Command::new(&install.node_executable);
    command
        .arg(&npm_cli)
        .arg("install")
        .arg("--global")
        .arg("--prefix")
        .arg(staging)
        .arg(format!("{PACKAGE}@{version}"))
        .arg("--ignore-scripts=false")
        .arg("--include=optional")
        .arg(format!("--allow-scripts={PACKAGE},better-sqlite3"))
        .arg("--registry")
        .arg(&install.registry)
        .env("NO_COLOR", "1")
        .env("TERM", "dumb")
        .env("PATH", runtime_path(install, ctx))
        .current_dir(ctx.home.clone().unwrap_or_else(|| PathBuf::from("/")))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    let mut child = command.spawn().with_context(|| format!("Cannot start {}", install.node_executable.display()))?;
    let stdout = child.stdout.take().context("Cannot obtain npm output")?;
    let stderr = child.stderr.take().context("Cannot obtain npm error output")?;
    let pump = tokio::join!(relay(stdout), relay(stderr));
    let status = child.wait().await.context("npm did not finish")?;
    let _ = pump;
    if !status.success() {
        bail!("npm install exited with {status}");
    }
    Ok(())
}

fn runtime_path(install: &Install, ctx: &RunContext) -> OsString {
    let mut path = OsString::new();
    if let Some(dir) = install.node_executable.parent() {
        path.push(dir);
    }
    if let Some(login) = &ctx.login_path {
        if !path.is_empty() {
            path.push(":");
        }
        path.push(login);
    }
    path
}

async fn relay<R: tokio::io::AsyncRead + Unpin>(reader: R) {
    let mut reader = BufReader::new(reader);
    let mut chunk = Vec::new();
    while reader.read_until(b'\n', &mut chunk).await.unwrap_or(0) > 0 {
        let line = String::from_utf8_lossy(&chunk);
        let line = line.trim_end();
        if !line.trim().is_empty() {
            println!("{line}");
        }
        chunk.clear();
    }
}

///
#[derive(Debug)]
struct Claim {
    path: PathBuf,
}

impl Claim {
    fn acquire(lock_dir: &Path) -> Result<Claim> {
        create_dir(lock_dir)?;
        let name = format!("{}-{}.claim", std::process::id(), unique_suffix());
        let path = lock_dir.join(&name);
        write_new(&path, "choosing\n")?;
        let ticket = std::fs::read_dir(lock_dir)
            .into_iter()
            .flatten()
            .filter_map(|entry| entry.ok())
            .filter_map(|entry| claim_ticket(&entry.path()))
            .max()
            .unwrap_or(0)
            + 1;
        write_atomic(&path, &format!("{ticket}\n"), 0o600)?;
        for other in claims(lock_dir)? {
            if other.name == name {
                continue;
            }
            let loses = match other.ticket {
                None => true,
                Some(value) if value < ticket => true,
                Some(value) if value == ticket => {
                    other.pid < std::process::id()
                        || (other.pid == std::process::id() && other.name.as_str() < name.as_str())
                }
                Some(_) => false,
            };
            if loses {
                let _ = std::fs::remove_file(&path);
                bail!("Another MiniMax Code update is already running ({other})");
            }
        }
        Ok(Claim { path })
    }
}

impl Drop for Claim {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

struct OtherClaim {
    name: String,
    pid: u32,
    ticket: Option<u64>,
}

impl std::fmt::Display for OtherClaim {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "pid {}", self.pid)
    }
}

fn claims(lock_dir: &Path) -> Result<Vec<OtherClaim>> {
    let mut out = Vec::new();
    for entry in std::fs::read_dir(lock_dir).into_iter().flatten().flatten() {
        let name = entry.file_name().to_string_lossy().to_string();
        if !name.ends_with(".claim") {
            continue;
        }
        let pid = name.split('-').next().and_then(|part| part.parse().ok()).unwrap_or(0);
        if !process_alive(pid) {
            continue;
        }
        out.push(OtherClaim { name, pid, ticket: claim_ticket(&entry.path()) });
    }
    Ok(out)
}

fn process_alive(pid: u32) -> bool {
    let Ok(pid) = libc::pid_t::try_from(pid) else { return false };
    let exists = unsafe { libc::kill(pid, 0) } == 0;
    exists || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

fn claim_ticket(path: &Path) -> Option<u64> {
    std::fs::read_to_string(path).ok()?.trim().parse().ok()
}

fn create_dir(path: &Path) -> Result<()> {
    std::fs::create_dir_all(path).with_context(|| format!("Cannot create {}", path.display()))?;
    set_mode(path, 0o700);
    Ok(())
}

fn write_atomic(path: &Path, contents: &str, mode: u32) -> Result<()> {
    let dir = path.parent().context("Path has no parent directory")?;
    create_dir(dir)?;
    let name = path.file_name().map(|name| name.to_string_lossy().to_string()).unwrap_or_else(|| "file".to_string());
    let temp = dir.join(format!(".{name}.tmp-{}-{}", std::process::id(), unique_suffix()));
    std::fs::write(&temp, contents).with_context(|| format!("Cannot write {}", temp.display()))?;
    set_mode(&temp, mode);
    std::fs::rename(&temp, path).with_context(|| format!("Cannot replace {}", path.display()))?;
    Ok(())
}

fn write_new(path: &Path, contents: &str) -> Result<()> {
    use std::io::Write;
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(path).with_context(|| format!("Cannot create {}", path.display()))?;
    file.write_all(contents.as_bytes())?;
    set_mode(path, 0o600);
    Ok(())
}

fn set_mode(path: &Path, mode: u32) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode));
    }
    #[cfg(not(unix))]
    {
        let _ = (path, mode);
    }
}

fn unique_suffix() -> String {
    let nanos = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|value| value.as_nanos()).unwrap_or(0);
    format!("{:x}{:x}", std::process::id(), nanos)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fake_install(root: &Path) -> Install {
        let runtime = root.join("runtime/node-v24.19.0-darwin-arm64");
        create_dir(&runtime.join("bin")).unwrap();
        create_dir(&runtime.join("lib/node_modules/npm/bin")).unwrap();
        std::fs::write(runtime.join("bin/node"), "#!/bin/sh\n").unwrap();
        std::fs::write(runtime.join("bin/npm"), "#!/bin/sh\n").unwrap();
        std::fs::write(runtime.join("lib/node_modules/npm/bin/npm-cli.js"), "// npm\n").unwrap();
        create_dir(&root.join("bin")).unwrap();
        create_dir(&root.join("releases")).unwrap();
        let install = Install {
            root: root.to_path_buf(),
            registry: "https://registry.npmjs.org/".to_string(),
            dist_tag: "latest".to_string(),
            npm_executable: runtime.join("bin/npm"),
            node_executable: runtime.join("bin/node"),
        };
        std::fs::write(root.join("bin/npm"), "#!/bin/sh\n").unwrap();
        write_install_metadata(&install).unwrap();
        install
    }

    fn fake_installer(version: &'static str) -> Installer {
        Arc::new(move |staging: &Path, _version: &str| {
            let staging = staging.to_path_buf();
            let version = version.to_string();
            Box::pin(async move {
                let root = package_root(&staging);
                create_dir(&root).unwrap();
                std::fs::write(
                    root.join("package.json"),
                    json!({
                        "name": PACKAGE,
                        "version": version,
                        "bin": {"mcode": "./cli.js", "mcode-tools": "./mcode-tools.js"},
                    })
                    .to_string(),
                )
                .unwrap();
                std::fs::write(root.join("cli.js"), "// cli\n").unwrap();
                std::fs::write(root.join("mcode-tools.js"), "// tools\n").unwrap();
                Ok(())
            })
        })
    }

    #[test]
    fn the_install_root_is_the_directory_above_bin() {
        assert_eq!(install_root(Path::new("/home/u/.minimax-code/bin/mcode")), Some(PathBuf::from("/home/u/.minimax-code")));
        assert_eq!(install_root(Path::new("/home/u/.local/bin/mcode")), Some(PathBuf::from("/home/u/.local")));
        assert_eq!(install_root(Path::new("/home/u/mcode")), None);
    }

    #[test]
    fn official_metadata_is_recognised_and_others_are_not() {
        let dir = tempfile::tempdir().unwrap();
        let install = fake_install(dir.path());
        let detected = detect(dir.path()).expect("official layout is recognised");
        assert_eq!(detected.root, dir.path());
        assert_eq!(detected.registry, "https://registry.npmjs.org/");
        assert_eq!(detected.dist_tag, "latest");
        assert_eq!(detected.npm_cli(), install.npm_cli());
        assert_eq!(detected.node_executable, install.node_executable);

        let other = tempfile::tempdir().unwrap();
        std::fs::write(other.path().join("install.json"), json!({"product": "something-else"}).to_string()).unwrap();
        assert!(detect(other.path()).is_err());
    }

    #[tokio::test]
    async fn the_upgrade_stages_installs_and_points_current_at_the_new_release() {
        let dir = tempfile::tempdir().unwrap();
        let install = fake_install(dir.path());
        std::fs::write(dir.path().join("current"), "0.8.2\n").unwrap();
        std::fs::create_dir_all(dir.path().join("releases/0.8.2")).unwrap();

        let outcome = upgrade_with(&install, "0.8.3", fake_installer("0.8.3")).await.expect("upgrade finishes");
        assert_eq!(outcome.version, "0.8.3");
        assert_eq!(outcome.release, "0.8.3");
        assert_eq!(outcome.previous.as_deref(), Some("0.8.2"));
        assert_eq!(std::fs::read_to_string(dir.path().join("current")).unwrap(), "0.8.3\n");
        assert!(dir.path().join("releases/0.8.3/lib/node_modules/@minimax-ai/code/cli.js").is_file());
        assert!(dir.path().join("releases/0.8.3/.mcode-launcher").is_file());
        assert!(dir.path().join("releases/0.8.3/.mcode-tools-launcher").is_file());
        assert!(dir.path().join("bin/mcode").is_file());
        let leftovers: Vec<_> = std::fs::read_dir(dir.path().join("releases")).unwrap().flatten().map(|e| e.file_name().to_string_lossy().to_string()).filter(|name| name.starts_with(".staging-")).collect();
        assert!(leftovers.is_empty(), "staging left behind: {leftovers:?}");
    }

    #[tokio::test]
    async fn a_failing_install_leaves_the_old_version_in_place() {
        let dir = tempfile::tempdir().unwrap();
        let install = fake_install(dir.path());
        std::fs::write(dir.path().join("current"), "0.8.2\n").unwrap();

        let failing: Installer = Arc::new(|_staging: &Path, _version: &str| Box::pin(async { bail!("npm install exited with 1") }));
        let error = upgrade_with(&install, "0.8.3", failing).await.expect_err("install failure surfaces");
        assert!(error.to_string().contains("npm install exited with 1"));
        assert_eq!(std::fs::read_to_string(dir.path().join("current")).unwrap(), "0.8.2\n");
        let leftovers: Vec<_> = std::fs::read_dir(dir.path().join("releases")).unwrap().flatten().map(|e| e.file_name().to_string_lossy().to_string()).filter(|name| name.starts_with(".staging-")).collect();
        assert!(leftovers.is_empty(), "staging left behind: {leftovers:?}");
    }

    #[test]
    fn two_updates_do_not_run_at_the_same_time() {
        let dir = tempfile::tempdir().unwrap();
        let install = fake_install(dir.path());
        let first = Claim::acquire(&install.lock_dir()).expect("first claim wins");
        let error = Claim::acquire(&install.lock_dir()).expect_err("second claim is refused");
        assert!(error.to_string().contains("already running"));
        drop(first);
        Claim::acquire(&install.lock_dir()).expect("claim is released");
    }

    #[test]
    fn the_launchers_match_the_official_templates() {
        let release_launcher = release_launcher(Path::new("/Users/u/.minimax-code/runtime/node-v24.19.0-darwin-arm64/bin/node"), "lib/node_modules/@minimax-ai/code/cli.js");
        assert!(release_launcher.starts_with("#!/bin/sh\nset -eu\n"));
        assert!(release_launcher.contains("node='/Users/u/.minimax-code/runtime/node-v24.19.0-darwin-arm64/bin/node'"));
        assert!(release_launcher.contains("exec \"$node\" \"$root/lib/node_modules/@minimax-ai/code/cli.js\" \"$@\""));
        let shim = root_shim(".mcode-launcher");
        assert!(shim.contains("release=$(tr -d \"\\r\\n\" < \"$root/current\")"));
        assert!(shim.contains("exec \"$root/releases/$release/.mcode-launcher\" \"$@\""));
    }
}