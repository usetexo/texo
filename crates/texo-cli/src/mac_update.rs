//! One verified Mac update engine shared by the native UI and account remotes.
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    io::Read,
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::Duration,
};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

fn base() -> &'static str {
    static BASE: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| {
        crate::update_base::normalize(option_env!("TEXO_MAC_UPDATE_BASE"), "https://dl.usetexo.com/texo/macos/")
    });
    &BASE
}
fn web_base() -> &'static str {
    static BASE: std::sync::LazyLock<String> = std::sync::LazyLock::new(|| {
        crate::update_base::normalize(option_env!("TEXO_WEB_MAC_UPDATE_BASE"), "https://dl.usetexo.com/texo/web/macos/")
    });
    &BASE
}
const MAX_ZIP: u64 = 512 * 1024 * 1024;
const MAX_UNPACKED: u64 = 2 * 1024 * 1024 * 1024;
const OFFICIAL_TEAM_ID: &str = "FH7R635JZ2";
const DEVELOPER_ID_APPLICATION_PREFIX: &str = "Developer ID Application: ";

const fn configured_nonempty<'a>(value: Option<&'a str>, fallback: &'a str) -> &'a str {
    match value {
        Some(raw) if !raw.is_empty() => raw,
        _ => fallback,
    }
}

#[cfg(test)]
const ID: &str = "com.usetexo.app";
#[cfg(not(test))]
const ID: &str = configured_nonempty(option_env!("TEXO_BUNDLE_ID"), "com.usetexo.app");

#[cfg(test)]
const NATIVE_BUNDLE: &str = "Texo.app";
#[cfg(not(test))]
const NATIVE_BUNDLE: &str = configured_nonempty(option_env!("TEXO_APP_BUNDLE_NAME"), "Texo.app");
const NATIVE_ACCEPTED_BUNDLES: &[&str] = &[NATIVE_BUNDLE];

/// The product is explicit at every trust boundary; Native remains the CLI default.
#[derive(Clone, Copy, Debug, Default, Deserialize, Serialize, PartialEq, Eq, clap::ValueEnum)]
#[serde(rename_all = "lowercase")]
pub enum Product {
    #[default]
    Native,
    Web,
}
impl Product {
    fn id(self) -> &'static str {
        match self {
            Self::Native => ID,
            Self::Web => "org.coai.texo.web",
        }
    }
    fn base(self) -> &'static str {
        match self {
            Self::Native => base(),
            Self::Web => web_base(),
        }
    }
    fn archive(self) -> &'static str {
        match self {
            Self::Native => "texo",
            Self::Web => "texo-web",
        }
    }
    fn bundle(self) -> &'static str {
        match self {
            Self::Native => NATIVE_BUNDLE,
            Self::Web => "texo-web.app",
        }
    }
    fn accepted_bundles(self) -> &'static [&'static str] {
        match self {
            Self::Native => NATIVE_ACCEPTED_BUNDLES,
            Self::Web => &["texo-web.app"],
        }
    }
    fn main(self) -> &'static str {
        match self {
            Self::Native => "Contents/MacOS/TexoApp",
            Self::Web => "Contents/MacOS/texo-web",
        }
    }
    fn cli(self) -> &'static str {
        match self {
            Self::Native => "Contents/MacOS/texo",
            Self::Web => "Contents/Resources/app/bin/texo",
        }
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Release {
    pub version_code: u64,
    pub version_name: String,
    pub build: String,
    pub arch: String,
    pub url: String,
    pub sha256: String,
    pub size: u64,
    pub min_system_version: String,
    pub notes: String,
}
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Manifest {
    pub schema_version: u32,
    pub releases: HashMap<String, Release>,
}
fn hex(value: &str, length: usize) -> bool {
    value.len() == length
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
impl Release {
    #[cfg(test)]
    pub fn validate(&self) -> Result<()> {
        self.validate_for(Product::Native)
    }
    fn validate_for(&self, product: Product) -> Result<()> {
        let wanted = format!(
            "{}releases/{}/{}-{}.zip",
            product.base(),
            self.build,
            product.archive(),
            self.arch
        );
        if !hex(&self.build, 40)
            || !hex(&self.sha256, 64)
            || !matches!(self.arch.as_str(), "arm64" | "x86_64")
            || self.url != wanted
            || self.version_code == 0
            || self.version_code > 4_000_000_000
            || self.version_name.is_empty()
            || self.version_name.len() > 100
            || self.notes.len() > 32_000
            || self.size == 0
            || self.size > MAX_ZIP
            || parse_os(&self.min_system_version).is_none()
        {
            bail!("Invalid update manifest");
        }
        Ok(())
    }
}
impl Manifest {
    pub fn validate(&self) -> Result<()> {
        self.validate_for(Product::Native)
    }
    fn validate_for(&self, product: Product) -> Result<()> {
        if self.schema_version != 1 || self.releases.is_empty() || self.releases.len() > 2 {
            bail!("Unsupported update manifest version");
        }
        for (arch, release) in &self.releases {
            release.validate_for(product)?;
            if arch != &release.arch {
                bail!("Update architecture mismatch");
            }
        }
        Ok(())
    }
}
fn arch() -> &'static str {
    if cfg!(target_arch = "aarch64") {
        "arm64"
    } else {
        "x86_64"
    }
}
fn bundle_version_at(exe: &Path) -> Option<(String, u64)> {
    let exe = exe.canonicalize().ok()?;
    if exe.parent()?.file_name()? != "MacOS" || exe.parent()?.parent()?.file_name()? != "Contents" {
        return None;
    }
    let app = exe.parent()?.parent()?.parent()?;
    if app.extension()? != "app" {
        return None;
    }
    // remote-info is also used by live peers; read all fields in one process
    // rather than spawning PlistBuddy once for every version field.
    let out = Command::new("/usr/bin/plutil")
        .args(["-convert", "json", "-o", "-"])
        .arg(app.join("Contents/Info.plist"))
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let info: serde_json::Value = serde_json::from_slice(&out.stdout).ok()?;
    if info["CFBundleIdentifier"].as_str()? != ID {
        return None;
    }
    let build = info["CFBundleVersion"].as_str()?.to_string();
    let core = info["TexoCoreBuildSHA"].as_str().unwrap_or(&build);
    let code = info["TexoVersionCode"].as_u64()?;
    if !(7..=40).contains(&build.len())
        || !hex(&build, build.len())
        || core != texo_proto::BUILD_SHA
    {
        return None;
    }
    Some((build, code))
}
pub(crate) fn bundle_version() -> Option<(String, u64)> {
    bundle_version_at(&std::env::current_exe().ok()?)
}
fn current_version() -> (String, u64) {
    bundle_version().unwrap_or_else(|| {
        (
            texo_proto::BUILD_SHA.to_string(),
            texo_proto::version::BUILD_VERSION_CODE.parse().unwrap_or(0),
        )
    })
}
pub(crate) fn product_versions(
    app: Option<&str>,
    core: &str,
    broker: Option<String>,
) -> (String, Option<String>) {
    match app {
        None => (core.to_string(), broker),
        Some(app) => {
            // Mac update clients (including older installers) verify product
            // versions. Translate only an exact component match; a stale broker
            // must never pass just because its SHA happens to equal the App SHA.
            let broker = broker.map(|value| {
                if value == core {
                    app.to_string()
                } else {
                    format!("core-mismatch:{value}")
                }
            });
            (app.to_string(), broker)
        }
    }
}
fn parse_os(value: &str) -> Option<Vec<u32>> {
    let parts: Option<Vec<_>> = value.split('.').map(|p| p.parse::<u32>().ok()).collect();
    parts.filter(|v| (2..=3).contains(&v.len()) && v.iter().all(|n| *n < 1000))
}
fn os_supported(minimum: &str, current: &str) -> bool {
    let Some(mut min) = parse_os(minimum) else {
        return false;
    };
    let Some(mut os) = parse_os(current.trim()) else {
        return false;
    };
    min.resize(3, 0);
    os.resize(3, 0);
    os >= min
}
fn http() -> Result<reqwest::Client> {
    Ok(reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(15))
        .build()?)
}
pub async fn manifest() -> Result<Manifest> {
    manifest_at(&format!("{}latest-v2.json", base())).await
}
async fn manifest_at(current: &str) -> Result<Manifest> {
    let client = http()?;
    let response = client
        .get(current)
        .header("Cache-Control", "no-cache")
        .send()
        .await?;
    let mut response = response.error_for_status()?;
    let mut bytes = Vec::new();
    while let Some(chunk) =
        tokio::time::timeout(Duration::from_secs(30), response.chunk()).await??
    {
        if bytes.len() + chunk.len() > 64 * 1024 {
            bail!("Update manifest too large");
        }
        bytes.extend(chunk);
    }
    let value: Manifest = serde_json::from_slice(&bytes)?;
    value.validate()?;
    Ok(value)
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct WebManifest {
    product: String,
    schema_version: u32,
    releases: HashMap<String, Release>,
}
async fn product_manifest(product: Product) -> Result<Option<Manifest>> {
    if product == Product::Native {
        return manifest().await.map(Some);
    }
    let mut response = http()?
        .get(format!("{}latest.json", product.base()))
        .header("Cache-Control", "no-cache")
        .send()
        .await?;
    if response.status() == reqwest::StatusCode::NOT_FOUND {
        return Ok(None);
    }
    response = response.error_for_status()?;
    let mut bytes = Vec::new();
    while let Some(chunk) =
        tokio::time::timeout(Duration::from_secs(30), response.chunk()).await??
    {
        if bytes.len() + chunk.len() > 64 * 1024 {
            bail!("Update manifest too large");
        }
        bytes.extend(chunk);
    }
    let web: WebManifest = serde_json::from_slice(&bytes)?;
    if web.product != product.id() {
        bail!("Update manifest product mismatch");
    }
    let manifest = Manifest {
        schema_version: web.schema_version,
        releases: web.releases,
    };
    manifest.validate_for(product)?;
    Ok(Some(manifest))
}
fn product_version(product: Product) -> Result<(String, u64)> {
    if product == Product::Native {
        return Ok(current_version());
    }
    let app = live_bundle_for(product)?;
    let build = plist(&app, "CFBundleVersion")?;
    let code = plist(&app, "TexoVersionCode")?.parse()?;
    if !hex(&build, 40) || plist(&app, "TexoCoreBuildSHA")? != texo_proto::BUILD_SHA {
        bail!("Web client and updater origins do not match");
    }
    Ok((build, code))
}
pub async fn check() -> Result<()> {
    check_for(Product::Native).await
}
pub async fn check_for(product: Product) -> Result<()> {
    if !cfg!(target_os = "macos") {
        bail!("This command is for Mac desktop updates");
    }
    let (current, code) = product_version(product)?;
    let skill_update = crate::skill_install::update_available();
    let Some(manifest) = product_manifest(product).await? else {
        println!(
            "{}",
            serde_json::json!({"available":false,"supported":true,"unavailable":true,"product":product.id(),"skill_update_available":skill_update})
        );
        return Ok(());
    };
    let release = manifest
        .releases
        .get(arch())
        .context("No update has been published for this architecture")?;
    let os = Command::new("/usr/bin/sw_vers")
        .arg("-productVersion")
        .output()?;
    let supported = os_supported(
        &release.min_system_version,
        &String::from_utf8_lossy(&os.stdout),
    );
    let same = release.build.starts_with(&current) && current.len() >= 7;
    println!(
        "{}",
        serde_json::json!({"currentVersion":current,"available":!same && release.version_code>code,"supported":supported,"release":release,"skill_update_available":skill_update})
    );
    Ok(())
}
fn hash(path: &Path) -> Result<String> {
    let mut file = std::fs::File::open(path)?;
    let mut digest = Sha256::new();
    let mut bytes = [0; 65536];
    loop {
        let n = file.read(&mut bytes)?;
        if n == 0 {
            break;
        }
        digest.update(&bytes[..n]);
    }
    Ok(format!("{:x}", digest.finalize()))
}
#[allow(dead_code)]
async fn download(release: &Release, directory: &Path) -> Result<PathBuf> {
    download_at(release, directory, &release.url).await
}
async fn download_at(release: &Release, directory: &Path, url: &str) -> Result<PathBuf> {
    download_at_for(Product::Native, release, directory, url).await
}
async fn download_at_for(
    product: Product,
    release: &Release,
    directory: &Path,
    url: &str,
) -> Result<PathBuf> {
    release.validate_for(product)?;
    std::fs::create_dir_all(directory)?;
    let target = directory.join("package.zip");
    if target.is_file()
        && target.metadata()?.len() == release.size
        && hash(&target)? == release.sha256
    {
        return Ok(target);
    }
    let part = directory.join("download.part");
    let client = http()?;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(1800);
    let mut failures = 0;
    loop {
        if tokio::time::Instant::now() >= deadline {
            bail!("Download incomplete; retry (resume data retained)");
        }
        let result = async {
            let offset = part.metadata().map(|m| m.len()).unwrap_or(0);
            if offset >= release.size {
                let _ = std::fs::remove_file(&part);
            }
            let offset = part.metadata().map(|m| m.len()).unwrap_or(0);
            let wanted_end = release.size - 1;
            let mut request = client
                .get(url)
                .header("Accept-Encoding", "identity");
            if offset > 0 {
                request = request.header("Range", format!("bytes={offset}-{wanted_end}"));
            }
            let mut response = tokio::time::timeout(Duration::from_secs(30), request.send())
                .await
                .context("Download connection timed out; retry")??;
            let (start, end) = match response.status().as_u16() {
                200 => (0, release.size - 1),
                206 if response
                    .headers()
                    .get("Content-Range")
                    .and_then(|x| x.to_str().ok())
                    == Some(&format!("bytes {offset}-{wanted_end}/{}", release.size)) =>
                {
                    (offset, wanted_end)
                }
                status => bail!("Package download failed or resume range mismatch (HTTP {status})"),
            };
            if response
                .content_length()
                .is_some_and(|n| n != end - start + 1)
            {
                bail!("Package length mismatch");
            }
            let mut file = tokio::fs::OpenOptions::new()
                .create(true)
                .write(true)
                .truncate(start == 0)
                .append(start > 0)
                .open(&part)
                .await?;
            let mut received = start;
            let mut percent = u64::MAX;
            let transfer = async {
                while let Some(bytes) =
                    tokio::time::timeout(Duration::from_secs(30), response.chunk())
                        .await
                        .context("Download stalled; retry")??
                {
                    received += bytes.len() as u64;
                    if received > end + 1 {
                        bail!("Package exceeds its declared size");
                    }
                    file.write_all(&bytes).await?;
                    let next = received * 100 / release.size;
                    if next != percent {
                        println!("Downloading {next}%");
                        percent = next;
                    }
                }
                Ok::<_, anyhow::Error>(())
            }
            .await;
            // Tokio File::write_all may only enqueue a blocking disk write.
            // Even on a broken response, finish it before retrying from metadata;
            // dropping the file early can race/truncate the next resume request.
            file.flush().await?;
            drop(file);
            transfer?;
            if received != end + 1 {
                bail!("Download incomplete");
            }
            if received < release.size {
                return Ok(false);
            }
            if hash(&part)? != release.sha256 {
                let _ = std::fs::remove_file(&part);
                bail!("Package verification failed");
            }
            std::fs::rename(&part, &target)?;
            Ok::<_, anyhow::Error>(true)
        }
        .await;
        match result {
            Ok(true) => return Ok(target),
            Ok(false) => failures = 0,
            Err(error) => {
                failures += 1;
                if failures >= 5 {
                    return Err(error);
                }
            }
        }
    }
}

/// Only the standard aliases of a versioned framework may be links. In
/// particular, arbitrary relative links and links beside executables are not
/// supported. The target always remains inside the same bundled framework.
#[cfg(test)]
fn framework_link(path: &str, target: &str) -> Result<String> {
    framework_link_for(Product::Native, path, target)
}
fn framework_link_for(product: Product, path: &str, target: &str) -> Result<String> {
    let parts: Vec<_> = path.split('/').collect();
    if parts.len() < 3
        || !product.accepted_bundles().contains(&parts[0])
        || parts[1..3] != ["Contents", "Frameworks"]
    {
        bail!("Link is not inside a bundled framework");
    }
    let index = parts
        .iter()
        .rposition(|p| p.ends_with(".framework"))
        .context("Link is not a framework alias")?;
    match &parts[index + 1..] {
        ["Versions", "Current"] => {
            if target == "Current"
                || !target
                    .as_bytes()
                    .first()
                    .is_some_and(u8::is_ascii_alphanumeric)
                || !target
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
            {
                bail!("Invalid framework version link");
            }
        }
        [leaf] => {
            let binary = parts[index].strip_suffix(".framework").unwrap();
            if ![
                "Resources",
                "Libraries",
                "Helpers",
                "Headers",
                "PrivateHeaders",
                "Modules",
                binary,
            ]
            .contains(leaf)
                || target != format!("Versions/Current/{leaf}")
            {
                bail!("Unsupported framework alias");
            }
        }
        _ => bail!("Unsupported framework link location"),
    }
    Ok(format!("{}/{}", parts[..parts.len() - 1].join("/"), target))
}

fn resolve_framework_link(path: &str, links: &HashMap<String, String>) -> Result<String> {
    let mut parts: Vec<String> = path.split('/').map(str::to_owned).collect();
    for _ in 0..=links.len() {
        let mut replaced = false;
        for end in 1..=parts.len() {
            if let Some(target) = links.get(&parts[..end].join("/")) {
                parts = target
                    .split('/')
                    .map(str::to_owned)
                    .chain(parts[end..].iter().cloned())
                    .collect();
                replaced = true;
                break;
            }
        }
        if !replaced {
            return Ok(parts.join("/"));
        }
    }
    bail!("Framework link cycle")
}

/// Validate the whole archive before writing. Extract regular entries into a
/// private directory first, then create the validated framework aliases. No
/// archived file is ever written through a symlink, regardless of ZIP order.
#[cfg(test)]
fn unpack(archive: &Path, directory: &Path) -> Result<PathBuf> {
    unpack_for(Product::Native, archive, directory)
}
fn unpack_for(product: Product, archive: &Path, directory: &Path) -> Result<PathBuf> {
    use std::io::{Seek, SeekFrom};
    use std::os::unix::fs::PermissionsExt;
    let mut zip = zip::ZipArchive::new(std::fs::File::open(archive)?)?;
    // zip's name index folds duplicate central-directory names. Count the raw
    // directory records too, otherwise a duplicate disappears before by_index.
    let mut central = std::fs::File::open(archive)?;
    central.seek(SeekFrom::Start(zip.central_directory_start()))?;
    let mut records = 0usize;
    loop {
        let mut header = [0u8; 46];
        central.read_exact(&mut header[..4])?;
        if header[..4] != [0x50, 0x4b, 0x01, 0x02] {
            break;
        }
        central.read_exact(&mut header[4..])?;
        let name = u16::from_le_bytes([header[28], header[29]]) as u64;
        let extra = u16::from_le_bytes([header[30], header[31]]) as u64;
        let comment = u16::from_le_bytes([header[32], header[33]]) as u64;
        records += 1;
        if name > 4096 || records > 100_000 {
            bail!("Abnormal package directory count or path length");
        }
        central.seek(SeekFrom::Current((name + extra + comment) as i64))?;
    }
    if records != zip.len() {
        bail!("Package contains duplicate or invalid directory records");
    }
    let mut total = 0u64;
    let mut names = std::collections::HashSet::new();
    let mut nodes = HashMap::new();
    let mut links = HashMap::new();
    let mut aliases = Vec::new();
    let mut bundle_root: Option<&'static str> = None;
    if zip.len() > 100_000 {
        bail!("Abnormal package file count");
    }
    for i in 0..zip.len() {
        let mut file = zip.by_index(i)?;
        let raw = file.name();
        let name = raw.strip_suffix('/').unwrap_or(raw).to_owned();
        let parts: Vec<_> = name.split('/').collect();
        if raw.contains(['\\', '\0'])
            || raw.len() > 4096
            || parts.len() > 128
            || parts.iter().any(|p| matches!(*p, "" | "." | ".."))
        {
            bail!("Invalid package path");
        }
        let path = file.enclosed_name().context("Package path escapes its root")?;
        if !names.insert(name.clone()) {
            bail!("Package contains duplicate paths");
        }
        total = total.checked_add(file.size()).context("Package size overflow")?;
        if total > MAX_UNPACKED {
            bail!("Uncompressed package size exceeds the limit");
        }
        let kind = file.unix_mode().unwrap_or(0) & 0o170000;
        if !matches!(kind, 0 | 0o100000 | 0o040000 | 0o120000) {
            bail!("Package contains unsupported device files");
        }
        if path.starts_with("__MACOSX") {
            continue;
        }
        let root = product
            .accepted_bundles()
            .iter()
            .copied()
            .find(|b| path.starts_with(b));
        let Some(root) = root else {
            bail!("Invalid package path");
        };
        if let Some(prev) = bundle_root {
            if prev != root {
                bail!("Package contains mixed application directories");
            }
        } else {
            bundle_root = Some(root);
        }
        if path
            .components()
            .any(|x| !matches!(x, std::path::Component::Normal(_)))
        {
            bail!("Invalid package path");
        }
        if kind == 0o120000 {
            if file.is_dir() || file.size() > 4096 {
                bail!("Framework link is too long or invalid");
            }
            let mut target = String::new();
            (&mut file).take(4097).read_to_string(&mut target)?;
            if target.len() > 4096 {
                bail!("Framework link is too long");
            }
            links.insert(name.clone(), framework_link_for(product, &name, &target)?);
            aliases.push((name.clone(), target));
            nodes.insert(name, "link");
        } else if file.is_dir() {
            if !matches!(kind, 0 | 0o040000) {
                bail!("Package directory type mismatch");
            }
            nodes.insert(name, "dir");
        } else {
            if !matches!(kind, 0 | 0o100000) {
                bail!("Package file type mismatch");
            }
            nodes.insert(name, "file");
        }
    }
    for name in nodes.keys().cloned().collect::<Vec<_>>() {
        let parts: Vec<_> = name.split('/').collect();
        for end in 1..parts.len() {
            let parent = parts[..end].join("/");
            if nodes.get(&parent).is_some_and(|kind| *kind != "dir") {
                bail!("Package path traverses a file or link");
            }
            nodes.entry(parent).or_insert("dir");
            if nodes.len() > 100_000 {
                bail!("Abnormal implicit package directory count");
            }
        }
    }
    for target in links.values() {
        if !nodes
            .get(&resolve_framework_link(target, &links)?)
            .is_some_and(|kind| matches!(*kind, "file" | "dir"))
        {
            bail!("Framework link target is not in the package");
        }
    }
    if directory.exists() {
        std::fs::remove_dir_all(directory)?;
    }
    std::fs::create_dir_all(directory)?;
    std::fs::set_permissions(directory, std::fs::Permissions::from_mode(0o700))?;
    for i in 0..zip.len() {
        let mut file = zip.by_index(i)?;
        let path = file.enclosed_name().context("Package path escapes its root")?;
        if path.starts_with("__MACOSX") {
            continue;
        }
        if file.unix_mode().unwrap_or(0) & 0o170000 == 0o120000 {
            continue;
        }
        let target = directory.join(path);
        if file.is_dir() {
            std::fs::create_dir_all(&target)?;
            continue;
        }
        std::fs::create_dir_all(target.parent().unwrap())?;
        let mut out = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&target)?;
        std::io::copy(&mut file, &mut out)?;
        std::fs::set_permissions(
            &target,
            std::fs::Permissions::from_mode(file.unix_mode().unwrap_or(0o644) & 0o777),
        )?;
    }
    for (name, target) in aliases {
        std::os::unix::fs::symlink(target, directory.join(name))?;
    }
    Ok(directory.join(bundle_root.unwrap_or_else(|| product.bundle())))
}
fn plist(app: &Path, key: &str) -> Result<String> {
    let out = Command::new("/usr/libexec/PlistBuddy")
        .args(["-c", &format!("Print :{key}")])
        .arg(app.join("Contents/Info.plist"))
        .output()?;
    if !out.status.success() {
        bail!("Package is missing {key}");
    }
    Ok(String::from_utf8(out.stdout)?.trim().to_string())
}
fn run(command: &mut Command) -> Result<()> {
    let out = command.output()?;
    if !out.status.success() {
        bail!("{}", String::from_utf8_lossy(&out.stderr).trim());
    }
    Ok(())
}
#[derive(Clone, Debug, PartialEq, Eq)]
enum SignerPolicy {
    /// Require an Apple-anchored Developer ID Application signature matching
    /// `team_id`; rejects ad-hoc signatures, non-Developer-ID certificates,
    /// and foreign Team IDs.
    DeveloperId { team_id: String },
    /// Verify signature integrity only (`codesign --verify [--deep] --strict`),
    /// allowing ad-hoc internal dev builds and unit-test fixtures.
    IntegrityOnly,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct CodesignDetails {
    adhoc: bool,
    team_id: Option<String>,
    authorities: Vec<String>,
}

fn is_valid_team_id(value: &str) -> bool {
    value.len() == 10
        && value
            .bytes()
            .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit())
}

fn developer_id_requirement(team_id: &str) -> Result<String> {
    if !is_valid_team_id(team_id) {
        bail!("Invalid expected TeamIdentifier: {team_id}");
    }
    Ok(format!(
        "anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ and certificate leaf[subject.OU] = \"{team_id}\""
    ))
}

fn parse_codesign_details(output: &str) -> CodesignDetails {
    let mut adhoc = false;
    let mut team_id = None;
    let mut authorities = Vec::new();
    for raw_line in output.lines() {
        let line = raw_line.trim();
        if line == "Signature=adhoc"
            || (line.starts_with("CodeDirectory ") && line.contains("(adhoc)"))
        {
            adhoc = true;
        } else if let Some(authority) = line.strip_prefix("Authority=") {
            let authority = authority.trim();
            if !authority.is_empty() {
                authorities.push(authority.to_string());
            }
        } else if let Some(team) = line.strip_prefix("TeamIdentifier=") {
            let team = team.trim();
            if !team.is_empty() && team != "not set" {
                team_id = Some(team.to_string());
            } else {
                team_id = None;
            }
        }
    }
    CodesignDetails {
        adhoc,
        team_id,
        authorities,
    }
}

fn verify_codesign_details(details: &CodesignDetails, expected_team_id: &str) -> Result<()> {
    if !is_valid_team_id(expected_team_id) {
        bail!("Invalid expected TeamIdentifier: {expected_team_id}");
    }
    if details.adhoc {
        bail!("Package uses an ad-hoc signature; Developer ID Application signature required");
    }
    let Some(actual_team) = details.team_id.as_deref() else {
        bail!("Package signature is missing TeamIdentifier; expected {expected_team_id}");
    };
    if actual_team != expected_team_id {
        bail!(
            "Package TeamIdentifier mismatch: got {actual_team}, expected {expected_team_id}"
        );
    }
    if !details
        .authorities
        .first()
        .is_some_and(|authority| authority.starts_with(DEVELOPER_ID_APPLICATION_PREFIX))
    {
        bail!("Package signature is not a Developer ID Application authority");
    }
    Ok(())
}

fn inspect_codesign_details(app: &Path) -> Result<CodesignDetails> {
    let out = Command::new("/usr/bin/codesign")
        .args(["-dv", "--verbose=2"])
        .arg(app)
        .output()?;
    if !out.status.success() {
        bail!("{}", String::from_utf8_lossy(&out.stderr).trim());
    }
    let mut combined = String::from_utf8_lossy(&out.stderr).into_owned();
    if !out.stdout.is_empty() {
        combined.push('\n');
        combined.push_str(&String::from_utf8_lossy(&out.stdout));
    }
    Ok(parse_codesign_details(&combined))
}

fn verify_codesign_code(app: &Path, deep: bool, requirement: Option<&str>) -> Result<()> {
    let mut command = Command::new("/usr/bin/codesign");
    command.arg("--verify");
    if deep {
        command.arg("--deep");
    }
    command.arg("--strict");
    if let Some(requirement) = requirement {
        command.arg(format!("-R={requirement}"));
    }
    command.arg(app);
    run(&mut command)
}

fn verify_bundle_signature_with<V, I>(
    app: &Path,
    deep: bool,
    policy: &SignerPolicy,
    verify_code: V,
    inspect_details: I,
) -> Result<()>
where
    V: FnOnce(&Path, bool, Option<&str>) -> Result<()>,
    I: FnOnce(&Path) -> Result<CodesignDetails>,
{
    match policy {
        SignerPolicy::IntegrityOnly => verify_code(app, deep, None),
        SignerPolicy::DeveloperId { team_id } => {
            let requirement = developer_id_requirement(team_id)?;
            let details = inspect_details(app)?;
            verify_codesign_details(&details, team_id)?;
            verify_code(app, deep, Some(&requirement))
        }
    }
}

fn verify_bundle_signature(app: &Path, deep: bool, policy: &SignerPolicy) -> Result<()> {
    verify_bundle_signature_with(
        app,
        deep,
        policy,
        verify_codesign_code,
        inspect_codesign_details,
    )
}

fn developer_id_team_of(app: &Path) -> Option<String> {
    let details = inspect_codesign_details(app).ok()?;
    let team_id = details.team_id.as_deref()?;
    verify_codesign_details(&details, team_id).ok()?;
    let requirement = developer_id_requirement(team_id).ok()?;
    verify_codesign_code(app, false, Some(&requirement)).ok()?;
    Some(team_id.to_string())
}

fn running_app_developer_id_team(product: Product) -> Option<String> {
    let app = live_bundle_for(product).ok()?;
    developer_id_team_of(&app)
}

fn resolve_signer_policy(require_notarized: bool, running_app_team: Option<&str>) -> SignerPolicy {
    if !require_notarized {
        return SignerPolicy::IntegrityOnly;
    }
    let team_id = running_app_team
        .filter(|team| is_valid_team_id(team))
        .unwrap_or(OFFICIAL_TEAM_ID)
        .to_string();
    SignerPolicy::DeveloperId { team_id }
}

fn default_signer_policy_for(require_notarized: bool, product: Product) -> SignerPolicy {
    let running_team = if require_notarized {
        running_app_developer_id_team(product)
    } else {
        None
    };
    resolve_signer_policy(require_notarized, running_team.as_deref())
}

#[cfg(test)]
fn default_signer_policy(_product: Product) -> SignerPolicy {
    SignerPolicy::IntegrityOnly
}

#[cfg(not(test))]
fn default_signer_policy(product: Product) -> SignerPolicy {
    default_signer_policy_for(!cfg!(texo_internal), product)
}

#[allow(dead_code)]
fn validate_app(app: &Path, release: &Release) -> Result<()> {
    validate_app_for(Product::Native, app, release)
}
fn validate_app_for(product: Product, app: &Path, release: &Release) -> Result<()> {
    let policy = default_signer_policy(product);
    validate_app_for_with_policy(product, app, release, &policy)
}
fn validate_app_for_with_policy(
    product: Product,
    app: &Path,
    release: &Release,
    policy: &SignerPolicy,
) -> Result<()> {
    validate_app_for_with_verifier(product, app, release, |target, deep| {
        verify_bundle_signature(target, deep, policy)
    })
}
fn validate_app_for_with_verifier<F>(
    product: Product,
    app: &Path,
    release: &Release,
    mut verify_signature: F,
) -> Result<()>
where
    F: FnMut(&Path, bool) -> Result<()>,
{
    release.validate_for(product)?;
    if plist(app, "CFBundleIdentifier")? != product.id()
        || plist(app, "CFBundleExecutable")?
            != if product == Product::Native {
                "TexoApp"
            } else {
                "texo-web"
            }
        || {
            let version = plist(app, "CFBundleVersion")?;
            version.len() < 7 || !release.build.starts_with(&version)
        }
        || plist(app, "TexoVersionCode")?.parse::<u64>()? != release.version_code
    {
        bail!("Package identity or version mismatch");
    }
    verify_signature(app, true)?;
    let binaries: Vec<String> = if product == Product::Native {
        ["TexoApp", "texo", "texo-agent"]
            .iter()
            .map(|n| format!("Contents/MacOS/{n}"))
            .collect()
    } else {
        if plist(app, "TexoUpdateProduct")? != product.id()
            || plist(app, "CFBundleVersion")? != release.build
            || !hex(&plist(app, "TexoCoreBuildSHA")?, 40)
            || plist(
                &app.join("Contents/Resources/app/native/Texo.app"),
                "CFBundleIdentifier",
            )? != "org.coai.texo.web.business"
            || plist(
                &app.join("Contents/Resources/app/native/Texo.app"),
                "TexoCoreBuildSHA",
            )? != plist(app, "TexoCoreBuildSHA")?
        {
            bail!("Web package layout or origin mismatch");
        }
        verify_signature(&app.join("Contents/Resources/app/native/Texo.app"), false)?;
        vec![
            product.main().into(),
            product.cli().into(),
            "Contents/Resources/app/bin/texo-agent".into(),
            "Contents/Resources/app/native/Texo.app/Contents/MacOS/TexoApp".into(),
            "Contents/Resources/app/native/Texo.app/Contents/MacOS/texo-agent".into(),
        ]
    };
    for binary in binaries {
        let path = app.join(binary);
        if std::fs::symlink_metadata(&path)?.file_type().is_symlink() || !path.is_file() {
            bail!("Invalid package executable path");
        }
        run(Command::new("/usr/bin/lipo")
            .arg(path)
            .args(["-verify_arch", &release.arch]))?;
    }
    let os = Command::new("/usr/bin/sw_vers")
        .arg("-productVersion")
        .output()?;
    if !os_supported(
        &release.min_system_version,
        &String::from_utf8_lossy(&os.stdout),
    ) {
        bail!("The new version requires a newer macOS version");
    }
    Ok(())
}
#[derive(Deserialize, Serialize)]
struct Staged {
    release: Release,
    app: PathBuf,
    #[serde(default)]
    product: Product,
}
fn read_stage(product: Product, stage: &Path) -> Result<Staged> {
    let staged: Staged = serde_json::from_slice(&std::fs::read(stage.join("staged.json"))?)?;
    if staged.product != product {
        bail!("Update stage product mismatch");
    }
    staged.release.validate_for(product)?;
    Ok(staged)
}
fn valid_request(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(i, b)| {
            if [8, 13, 18, 23].contains(&i) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
}
fn atomic_json(path: &Path, value: &impl Serialize) -> Result<()> {
    use std::io::Write;
    let temp = path.with_extension(format!("{}.new", rand::random::<u64>()));
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&temp)?;
    file.write_all(&serde_json::to_vec(value)?)?;
    file.sync_all()?;
    drop(file);
    std::fs::rename(temp, path)?;
    std::fs::File::open(path.parent().context("Invalid receipt path")?)?.sync_all()?;
    Ok(())
}
fn web_root() -> PathBuf {
    texo_proto::paths::root().join("updates/web")
}

fn prune_native_stages(updates_root: &Path, keep_build: &str) {
    let Ok(entries) = std::fs::read_dir(updates_root) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
            continue;
        }
        let name = entry.file_name();
        let Some(name) = name.to_str() else {
            continue;
        };
        if !hex(name, 40) || name == keep_build {
            continue;
        }
        if let Ok(_lock) =
            lock_native_stage(&path, rustix::fs::FlockOperation::NonBlockingLockExclusive)
        {
            let _ = std::fs::remove_dir_all(&path);
        }
    }
}

// Open the directory itself so a linked cache cannot redirect cleanup elsewhere.
fn lock_native_stage(
    path: &Path,
    operation: rustix::fs::FlockOperation,
) -> std::io::Result<std::fs::File> {
    use std::os::unix::fs::OpenOptionsExt;
    let dir = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(path)?;
    rustix::fs::flock(&dir, operation)?;
    Ok(dir)
}

fn clean_installed_native_stage(updates: &Path, build: &str) -> Result<()> {
    if !hex(build, 40) || !std::fs::symlink_metadata(updates).is_ok_and(|m| m.is_dir()) {
        return Ok(());
    }
    // Remote installers have their own temporary stage. Only clean our managed
    // cache for the installed build, never a caller-supplied path or a newer build.
    let path = updates.join(build);
    let _lock = match lock_native_stage(&path, rustix::fs::FlockOperation::LockExclusive) {
        Ok(lock) => lock,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(e) => return Err(e.into()),
    };
    for name in [
        "staged.json",
        "package.zip",
        "download.part",
        "installer-texo",
        "unpacked",
    ] {
        let item = path.join(name);
        let result =
            if name == "unpacked" && std::fs::symlink_metadata(&item).is_ok_and(|m| m.is_dir()) {
                std::fs::remove_dir_all(&item)
            } else {
                std::fs::remove_file(&item)
            };
        if let Err(e) = result {
            if e.kind() != std::io::ErrorKind::NotFound {
                return Err(e).with_context(|| format!("Cleaning {}", item.display()));
            }
        }
    }
    Ok(())
}

fn backup_version_code(name: &str, product: Product) -> Option<u64> {
    let rest = match name.strip_prefix("texo-before-update-") {
        Some(rest) => rest,
        None if product == Product::Native => name.strip_prefix("ctx-before-update-")?,
        None => return None,
    };
    let (version, nonce) = rest.strip_suffix(".app")?.split_once('-')?;
    nonce.parse::<u64>().ok()?;
    version.parse().ok()
}

fn prune_old_backups(
    product: Product,
    backups: &Path,
    keep_latest: usize,
    preserve: Option<&Path>,
) {
    if !std::fs::symlink_metadata(backups).is_ok_and(|m| m.is_dir()) {
        return;
    }
    let Ok(entries) = std::fs::read_dir(backups) else {
        return;
    };
    let preserve_name = preserve.and_then(Path::file_name).map(std::ffi::OsStr::to_os_string);
    struct BackupEntry {
        path: PathBuf,
        is_preserved: bool,
        version_code: u64,
        modified: std::time::SystemTime,
        name: String,
    }
    let mut items = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.file_type().is_symlink() || !meta.file_type().is_dir() {
            continue;
        }
        let file_name = entry.file_name();
        let Some(name) = file_name.to_str() else {
            continue;
        };
        let Some(version_code) = backup_version_code(name, product) else {
            continue;
        };
        if product == Product::Native {
            let Ok(id) = plist(&path, "CFBundleIdentifier") else {
                continue;
            };
            let owned = id == ID
                || match ID {
                    "com.usetexo.app" => matches!(
                        id.as_str(),
                        "com.usetexo.legacy" | "com.usetexo.app"
                    ),
                    "com.usetexo.app.dev" => id == "com.usetexo.app.dev",
                    _ => false,
                };
            if !owned {
                continue;
            }
        }
        let is_preserved = preserve_name.as_deref() == Some(file_name.as_os_str());
        let modified = meta.modified().unwrap_or(std::time::SystemTime::UNIX_EPOCH);
        items.push(BackupEntry {
            path,
            is_preserved,
            version_code,
            modified,
            name: name.to_owned(),
        });
    }
    items.sort_by(|a, b| {
        b.is_preserved
            .cmp(&a.is_preserved)
            .then_with(|| b.version_code.cmp(&a.version_code))
            .then_with(|| b.modified.cmp(&a.modified))
            .then_with(|| b.name.cmp(&a.name))
    });
    for (index, item) in items.iter().enumerate() {
        if index >= keep_latest && !item.is_preserved {
            let _ = std::fs::remove_dir_all(&item.path);
        }
    }
}

fn stage_already_ready(product: Product, root: &Path, release: &Release) -> bool {
    let Ok(staged) = read_stage(product, root) else {
        return false;
    };
    if staged.release != *release || !staged.app.starts_with(root) {
        return false;
    }
    let package = root.join("package.zip");
    let Ok(meta) = package.metadata() else {
        return false;
    };
    if meta.len() != release.size
        || hash(&package).ok().as_deref() != Some(release.sha256.as_str())
    {
        return false;
    }
    validate_app_for(product, &staged.app, release).is_ok()
}

pub async fn prepare() -> Result<()> {
    prepare_for(Product::Native, None).await
}
pub async fn prepare_for(product: Product, build: Option<&str>) -> Result<()> {
    if !cfg!(target_os = "macos") {
        bail!("This command is for Mac desktop updates");
    }
    if product == Product::Web {
        product_version(product)?;
    }
    let release = product_manifest(product)
        .await?
        .context("No Web update available")?
        .releases
        .remove(arch())
        .context("No update has been published for this architecture")?;
    if build.is_some_and(|b| b != release.build) {
        bail!("Update manifest changed; check again");
    }
    let root = if product == Product::Web {
        web_root()
    } else {
        texo_proto::paths::root().join("updates")
    }
    .join(&release.build);
    let _native_stage_lock = if product == Product::Native {
        std::fs::create_dir_all(&root)?;
        Some(
            lock_native_stage(&root, rustix::fs::FlockOperation::NonBlockingLockExclusive)
                .context("Update cache is in use")?,
        )
    } else {
        None
    };
    if product == Product::Web && root.join("install.json").exists() {
        bail!("An installation request already exists for this update; check the original receipt first");
    }
    if !stage_already_ready(product, &root, &release) {
        let zip = download_at_for(product, &release, &root, &release.url).await?;
        let app = unpack_for(product, &zip, &root.join("unpacked"))?;
        validate_app_for(product, &app, &release)?;
        atomic_json(
            &root.join("staged.json"),
            &Staged {
                release: release.clone(),
                app,
                product,
            },
        )?;
    }
    if product == Product::Native {
        prune_native_stages(&texo_proto::paths::root().join("updates"), &release.build);
    } else if product == Product::Web {
        atomic_json(
            &web_root().join("current.json"),
            &serde_json::json!({"stage":root}),
        )?;
    }
    println!("{}", serde_json::json!({"stage":root}));
    Ok(())
}
#[allow(dead_code)]
fn live_bundle() -> Result<PathBuf> {
    live_bundle_for(Product::Native)
}
fn live_bundle_for(product: Product) -> Result<PathBuf> {
    let exe = std::env::current_exe()?.canonicalize()?;
    if product == Product::Web {
        let app = exe.ancestors().nth(5).context("Update from the official Web client")?;
        if !app.is_absolute()
            || app.extension().is_none_or(|x| x != "app")
            || app.join(product.cli()) != exe
            || plist(app, "CFBundleIdentifier")? != product.id()
            || plist(app, "TexoUpdateProduct")? != product.id()
        {
            bail!("Update from the official Web client");
        }
        return Ok(app.into());
    }
    let app = exe
        .parent()
        .and_then(Path::parent)
        .and_then(Path::parent)
        .context("Update from the official Texo.app")?;
    if app.extension().is_none_or(|x| x != "app") || plist(app, "CFBundleIdentifier")? != ID {
        bail!("Update from the official Texo.app");
    }
    Ok(app.to_path_buf())
}
#[path = "mac_update_web_journal.rs"]
mod web_journal;
pub fn install(stage: &Path, wait_pid: Option<u32>, relaunch: bool) -> Result<()> {
    install_native(stage, wait_pid, relaunch)
}
pub fn install_for(
    product: Product,
    stage: &Path,
    wait_pid: Option<u32>,
    relaunch: bool,
    request: Option<&str>,
    retry_of: Option<&str>,
) -> Result<()> {
    if product == Product::Native {
        return install_native(stage, wait_pid, relaunch);
    }
    let stage = stage.canonicalize()?;
    let staged = read_stage(product, &stage)?;
    let target = live_bundle_for(product)?.canonicalize()?;
    let binding = web_journal::Binding {
        format: 1,
        product,
        request: request.context("Web installation requires the original request UUID")?.into(),
        stage: stage.clone(),
        target: target.clone(),
        release: staged.release.clone(),
        wait_pid,
        relaunch,
        relaunch_if_running: false,
        retry_of: retry_of.map(str::to_string),
    };
    let admission = web_journal::admission_lock(&stage)?;
    if !web_journal::reserve(&binding)? {
        println!("{}", web_journal::projection(&binding)?);
        return Ok(());
    }
    drop(admission);
    // Reserve the complete input before fallible preparation. A definite local
    // preparation/spawn failure receives its own immutable terminal result.
    let launch = (|| -> Result<()> {
        let package = stage.join("package.zip");
        if package.metadata()?.len() != staged.release.size
            || hash(&package)? != staged.release.sha256
        {
            bail!("Package is no longer valid");
        }
        let app = unpack_for(
            product,
            &package,
            &stage.join(format!("installer-verified-{}", rand::random::<u64>())),
        )?;
        let _cleanup = Cleanup(app.parent().unwrap().into());
        validate_app_for(product, &app, &staged.release)?;
        let request_dir = web_journal::binding_path(&binding)?
            .parent()
            .unwrap()
            .to_path_buf();
        let helper = request_dir.join("installer-texo");
        std::fs::copy(app.join(product.cli()), &helper)?;
        let log = std::fs::File::create(request_dir.join("install.log"))?;
        let mut command = Command::new(helper);
        command
            .args(["update", "--product", "web", "apply", "--stage"])
            .arg(&stage)
            .arg("--target")
            .arg(&target)
            .arg("--receipt")
            .arg(web_journal::binding_path(&binding)?);
        if let Some(pid) = wait_pid {
            command.arg("--wait-pid").arg(pid.to_string());
        }
        if relaunch {
            command.arg("--relaunch");
        }
        command
            .stdin(Stdio::null())
            .stdout(Stdio::from(log.try_clone()?))
            .stderr(Stdio::from(log));
        use std::os::unix::process::CommandExt;
        unsafe {
            command.pre_exec(|| {
                rustix::process::setsid()
                    .map(|_| ())
                    .map_err(std::io::Error::from)
            });
        }
        command.spawn()?;
        Ok(())
    })();
    if launch.is_err() && web_journal::claim(&binding)? {
        web_journal::finish(&binding, &launch)?;
    }
    println!("{}", web_journal::projection(&binding)?);
    launch
}
fn install_native(stage: &Path, wait_pid: Option<u32>, relaunch: bool) -> Result<()> {
    let staged: Staged = serde_json::from_slice(&std::fs::read(stage.join("staged.json"))?)?;
    validate_app(&staged.app, &staged.release)?;
    let target = live_bundle()?;
    let helper = stage.join("installer-texo");
    std::fs::copy(staged.app.join("Contents/MacOS/texo"), &helper)?;
    let log = std::fs::File::create(stage.join("install.log"))?;
    let mut command = Command::new(helper);
    command
        .arg("update")
        .arg("apply")
        .arg("--stage")
        .arg(stage)
        .arg("--target")
        .arg(target);
    if let Some(pid) = wait_pid {
        command.arg("--wait-pid").arg(pid.to_string());
    }
    if relaunch {
        command.arg("--relaunch");
    }
    command
        .stdin(Stdio::null())
        .stdout(Stdio::from(log.try_clone()?))
        .stderr(Stdio::from(log));
    use std::os::unix::process::CommandExt;
    unsafe {
        command.pre_exec(|| {
            rustix::process::setsid()
                .map(|_| ())
                .map_err(std::io::Error::from)
        });
    }
    command.spawn()?;
    println!("Update prepared; quit the app to install");
    Ok(())
}

// The CLI and PTY host use the same executable. Only stop the engine role.
fn engine_pids(target: &Path, product: Product) -> Result<Vec<u32>> {
    engine_pids_at(target, product.cli())
}
fn engine_pids_at(target: &Path, cli: &str) -> Result<Vec<u32>> {
    let path = target.join(cli);
    let expected = path.to_string_lossy();
    let mut engines = Vec::new();
    for pid in matching_pids(target, cli)? {
        let output = Command::new("/bin/ps")
            .args(["-ww", "-p", &pid.to_string(), "-o", "command="])
            .output()?;
        let command = String::from_utf8(output.stdout)?;
        if matches!(
            command.trim().strip_prefix(expected.as_ref()),
            Some(" engine" | " __engine" | " __broker")
        ) {
            engines.push(pid);
        }
    }
    Ok(engines)
}
fn matching_pids(target: &Path, binary: &str) -> Result<Vec<u32>> {
    let out = Command::new("/bin/ps")
        .args(["-axo", "pid=,comm="])
        .output()?;
    let wanted_path = if binary.contains('/') {
        target.join(binary)
    } else {
        target.join("Contents/MacOS").join(binary)
    };
    let wanted = wanted_path.canonicalize().unwrap_or(wanted_path);
    Ok(String::from_utf8(out.stdout)?
        .lines()
        .filter_map(|line| {
            let line = line.trim();
            let i = line.find(char::is_whitespace)?;
            let pid = line[..i].parse().ok()?;
            (Path::new(line[i..].trim()).canonicalize().ok().as_ref() == Some(&wanted))
                .then_some(pid)
        })
        .collect())
}
struct Cleanup(PathBuf);
impl Drop for Cleanup {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
struct Lock(PathBuf);
impl Drop for Lock {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
struct InstalledApp {
    destination: PathBuf,
    id: &'static str,
    main: &'static str,
    cli: &'static str,
    broker: Option<&'static str>,
    version_key: &'static str,
}
fn installed_app(product: Product, target: &Path) -> Result<InstalledApp> {
    if !target.is_absolute()
        || target.extension().is_none_or(|x| x != "app")
        || !std::fs::symlink_metadata(target)?.file_type().is_dir()
    {
        bail!("Update target is not a supported application directory");
    }
    let id = plist(target, "CFBundleIdentifier")?;
    let is_external_native = product == Product::Native && ID == "com.usetexo.app";
    let legacy = is_external_native
        && id == "com.usetexo.legacy"
        && matches!(
            target.file_name().and_then(|n| n.to_str()),
            Some("ctx.app" | "Texo.app")
        );
    let legacy_texo = (is_external_native && id == "com.usetexo.app")
        || (product == Product::Native
            && ID == "com.usetexo.app.dev"
            && id == "com.usetexo.app.dev");
    if id != product.id() && !legacy && !legacy_texo {
        bail!("Update target is neither Texo.app nor a valid legacy ctx.app");
    }
    let app = if legacy {
        InstalledApp {
            destination: target.with_file_name("Texo.app"),
            id: "com.usetexo.legacy",
            main: "Contents/MacOS/Context",
            cli: "Contents/MacOS/ctx",
            broker: Some("Contents/MacOS/ctx-broker"),
            version_key: "CTXVersionCode",
        }
    } else {
        InstalledApp {
            destination: if is_external_native
                && target.file_name().is_some_and(|n| n == "ctx.app")
            {
                target.with_file_name("Texo.app")
            } else {
                target.into()
            },
            id: product.id(),
            main: product.main(),
            cli: product.cli(),
            broker: None,
            version_key: "TexoVersionCode",
        }
    };
    if legacy {
        if plist(target, "CFBundleExecutable")? != "Context" {
            bail!("Legacy ctx.app main executable identity mismatch");
        }
        for path in [Some(app.main), Some(app.cli), app.broker]
            .into_iter()
            .flatten()
        {
            if !std::fs::symlink_metadata(target.join(path))?
                .file_type()
                .is_file()
            {
                bail!("Invalid legacy ctx.app executable path");
            }
        }
    }
    if app.destination != target && std::fs::symlink_metadata(&app.destination).is_ok() {
        bail!("Texo.app already exists; legacy ctx.app is unchanged");
    }
    Ok(app)
}

// Never overwrite a concurrent destination, including an empty directory or symlink.
#[cfg(any(target_os = "macos", target_os = "linux"))]
fn rename_exclusive(from: &Path, to: &Path) -> Result<()> {
    rustix::fs::renameat_with(
        rustix::fs::CWD,
        from,
        rustix::fs::CWD,
        to,
        rustix::fs::RenameFlags::NOREPLACE,
    )?;
    Ok(())
}
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn rename_exclusive(_from: &Path, _to: &Path) -> Result<()> {
    bail!("This platform does not support safe application replacement")
}
struct BundleSwap<'a> {
    original: &'a Path,
    destination: &'a Path,
    previous: &'a Path,
}
impl<'a> BundleSwap<'a> {
    fn install(
        incoming: &Path,
        original: &'a Path,
        destination: &'a Path,
        previous: &'a Path,
    ) -> Result<Self> {
        rename_exclusive(original, previous)?;
        if let Err(error) = rename_exclusive(incoming, destination) {
            rename_exclusive(previous, original)
                .context("Replacement failed and original directory could not be restored; previous version remains in the staged backup")?;
            return Err(error);
        }
        Ok(Self {
            original,
            destination,
            previous,
        })
    }
    fn rollback(&self) -> Result<()> {
        let failed = self
            .destination
            .parent()
            .context("Invalid installation location")?
            .join(format!(".texo-update-failed-{}", rand::random::<u64>()));
        // Restore availability before attempting recursive cleanup. A sealed or
        // read-only child can prevent deletion while its bundle is still movable.
        rename_exclusive(self.destination, &failed)?;
        rename_exclusive(self.previous, self.original)
            .with_context(|| format!("Failed to restore previous version; failed new version retained at {}", failed.display()))?;
        if let Err(error) = std::fs::remove_dir_all(&failed) {
            eprintln!(
                "Previous version restored; failed new version not yet cleaned up: {} ({error})",
                failed.display()
            );
        }
        Ok(())
    }
}
fn installed_engine_pids(target: &Path, app: &InstalledApp) -> Result<Vec<u32>> {
    if let Some(broker) = app.broker {
        matching_pids(target, broker)
    } else {
        engine_pids_at(target, app.cli)
    }
}
async fn restart_original(target: &Path, installed: &InstalledApp, relaunch: bool) {
    let _ = tokio::time::timeout(
        Duration::from_secs(20),
        tokio::process::Command::new(target.join(installed.cli))
            .args(["remote-info", "--start"])
            .output(),
    )
    .await;
    if relaunch {
        let _ = Command::new("/usr/bin/open").arg("-a").arg(target).status();
    }
}
async fn apply_inner(
    product: Product,
    stage: &Path,
    target: &Path,
    wait_pid: Option<u32>,
    relaunch: bool,
) -> Result<()> {
    apply_inner_with_backups(
        product,
        stage,
        target,
        wait_pid,
        relaunch,
        &texo_proto::paths::root().join("backups"),
        texo_storage::root_migration::prepare_environment,
    )
    .await
}
async fn apply_inner_with_backups(
    product: Product,
    stage: &Path,
    target: &Path,
    wait_pid: Option<u32>,
    relaunch: bool,
    backups: &Path,
    prepare_data_root: impl FnOnce() -> Result<Option<PathBuf>>,
) -> Result<()> {
    if !cfg!(target_os = "macos") {
        bail!("Mac installer can only run on macOS");
    }
    let staged = read_stage(product, stage)?;
    let package = stage.join("package.zip");
    if package.metadata()?.len() != staged.release.size || hash(&package)? != staged.release.sha256
    {
        bail!("Package is no longer valid; download it again");
    }
    let verification_dir = Cleanup(stage.join(format!("verified-{}", rand::random::<u64>())));
    let verified = unpack_for(product, &package, &verification_dir.0)?;
    let staged = Staged {
        release: staged.release,
        app: verified,
        product,
    };
    validate_app_for(product, &staged.app, &staged.release)?;
    let installed_app = installed_app(product, target)?;
    if product == Product::Web
        && (plist(target, "TexoUpdateProduct")? != product.id()
            || plist(target, "CFBundleExecutable")? != "texo-web"
            || !hex(&plist(target, "CFBundleVersion")?, 40)
            || plist(target, installed_app.version_key)?
                .parse::<u64>()
                .is_err()
            || std::fs::symlink_metadata(target)?.file_type().is_symlink())
    {
        bail!("Web update target layout mismatch");
    }
    let installed = plist(target, "CFBundleVersion")?;
    if staged.release.build.starts_with(&installed)
        && installed.len() >= 7
        && installed_app.destination == target
        && installed_app.broker.is_none()
    {
        if product == Product::Web {
            bail!("Current version cannot confirm the original installation request; check the original receipt");
        }
        println!("Already on this version");
        return Ok(());
    }
    if let Ok(value) = plist(target, installed_app.version_key) {
        if value
            .parse::<u64>()
            .is_ok_and(|code| rejects_version_code(product, product.id(), code, staged.release.version_code))
        {
            bail!("Refusing to downgrade or replace the same version with a different build");
        }
    }
    let parent = target.parent().context("Invalid installation location")?;
    let lock = parent.join(if product == Product::Web {
        ".texo-web-update.lock"
    } else {
        ".texo-update.lock"
    });
    std::fs::create_dir(&lock).context("Cannot write to installation location, or another update is running")?;
    let _lock = Lock(lock);
    let incoming = parent.join(format!(".texo-update-{}", rand::random::<u64>()));
    let _incoming = Cleanup(incoming.clone());
    run(Command::new("/usr/bin/ditto")
        .arg(&staged.app)
        .arg(&incoming))?;
    validate_app_for(product, &incoming, &staged.release)?;
    if let Some(pid) = wait_pid {
        for _ in 0..300 {
            if !matching_pids(target, installed_app.main)?.contains(&pid) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        if matching_pids(target, installed_app.main)?.contains(&pid) {
            let _ = std::fs::remove_dir_all(&incoming);
            bail!("Quit texo first; previous version is unchanged");
        }
    } else if !matching_pids(target, installed_app.main)?.is_empty() {
        if product == Product::Web {
            bail!("Quit the Web client first; previous version is unchanged");
        }
        run(Command::new("/usr/bin/osascript").args([
            "-e",
            &format!("tell application id \"{}\" to quit", installed_app.id),
        ]))?;
        for _ in 0..100 {
            if matching_pids(target, installed_app.main)?.is_empty() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        if !matching_pids(target, installed_app.main)?.is_empty() {
            bail!("Target texo has not exited; previous version is unchanged");
        }
    }
    if product == Product::Web
        && (!matching_pids(target, installed_app.main)?.is_empty()
            || !matching_pids(
                target,
                "Contents/Resources/app/native/Texo.app/Contents/MacOS/TexoApp",
            )?
            .is_empty())
    {
        bail!("Web client has not fully exited; previous version is unchanged");
    }
    for pid in installed_engine_pids(target, &installed_app)? {
        let _ = rustix::process::kill_process(
            rustix::process::Pid::from_raw(pid as i32).context("Invalid PID")?,
            rustix::process::Signal::TERM,
        );
    }
    for _ in 0..100 {
        if installed_engine_pids(target, &installed_app)?.is_empty() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    if !installed_engine_pids(target, &installed_app)?.is_empty() {
        bail!("Target broker has not exited; previous version is unchanged");
    }
    // Storage is now released. Migrate before a backup makes the new root nonempty.
    // Keep the entry injectable: in-process tests must never migrate the user's HOME.
    if let Err(error) = prepare_data_root() {
        restart_original(target, &installed_app, relaunch).await;
        return Err(error).context("Data root migration failed; previous installation package is unchanged and restarting the previous version was attempted");
    }
    // Native rolls back from the original bundle retained by BundleSwap until verification.
    let web_backup = if product == Product::Web {
        std::fs::create_dir_all(backups)?;
        let path = backups.join(format!(
            "texo-before-update-{}-{}.app",
            staged.release.version_code,
            rand::random::<u64>()
        ));
        run(Command::new("/usr/bin/ditto").arg(target).arg(&path))?;
        Some(path)
    } else {
        None
    };
    let previous = parent.join(format!(".texo-update-old-{}", rand::random::<u64>()));
    let destination = installed_app.destination.as_path();
    let swap = match BundleSwap::install(&incoming, target, destination, &previous) {
        Ok(swap) => swap,
        Err(error) => {
            // A failed incoming rename already restored the original directory.
            // Restart the original broker just as after a failed version check.
            if !previous.exists() && target.is_dir() {
                restart_original(target, &installed_app, relaunch).await;
            }
            return Err(error);
        }
    };
    let replace = validate_app_for(product, destination, &staged.release);
    let verify = if replace.is_ok() {
        let mut command = tokio::process::Command::new(destination.join(product.cli()));
        command
            .args(["remote-info", "--start"])
            .stdin(Stdio::null());
        async {
            let out = tokio::time::timeout(Duration::from_secs(20), command.output()).await??;
            if !out.status.success() {
                bail!("New broker failed to start");
            }
            let info: texo_proto::remote::RemoteInfo = serde_json::from_slice(&out.stdout)?;
            let expected = if product == Product::Web {
                plist(destination, "TexoCoreBuildSHA")?
            } else {
                staged.release.build.clone()
            };
            if (product == Product::Web
                && (info.build != expected
                    || info.broker_build.as_deref() != Some(expected.as_str())))
                || !expected.starts_with(&info.build)
                || !info
                    .broker_build
                    .as_ref()
                    .is_some_and(|v| expected.starts_with(v))
            {
                bail!("New broker version verification failed");
            }
            Ok::<_, anyhow::Error>(())
        }
        .await
    } else {
        replace
    };
    if let Err(error) = verify {
        for pid in engine_pids(destination, product)? {
            if let Some(pid) = rustix::process::Pid::from_raw(pid as i32) {
                let _ = rustix::process::kill_process(pid, rustix::process::Signal::TERM);
            }
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
        swap.rollback()?;
        restart_original(target, &installed_app, relaunch).await;
        bail!("Installation failed; restored the previous version: {error}");
    }
    let _ = std::fs::remove_dir_all(&previous);
    if let Some(backup) = &web_backup {
        prune_old_backups(Product::Web, backups, 2, Some(backup));
    } else {
        prune_old_backups(Product::Native, backups, 0, None);
        if let Err(error) = clean_installed_native_stage(
            &texo_proto::paths::root().join("updates"),
            &staged.release.build,
        ) {
            eprintln!("Installed update; cache cleanup incomplete: {error:#}");
        }
    }
    if relaunch {
        if run(Command::new("/usr/bin/open").args(["-a"]).arg(destination)).is_err() {
            eprintln!("New version installed; open texo manually on the target machine");
        }
    }
    println!("✓ texo updated to {}", staged.release.version_name);
    Ok(())
}

pub async fn apply_for(
    product: Product,
    stage: &Path,
    target: &Path,
    wait_pid: Option<u32>,
    relaunch: bool,
    relaunch_if_running: bool,
    receipt: Option<&Path>,
) -> Result<()> {
    if product == Product::Web {
        let stage = stage.canonicalize()?;
        let path = receipt.context("Web installation must retain the original request receipt")?;
        let id = path
            .parent()
            .and_then(Path::file_name)
            .and_then(|s| s.to_str())
            .context("Invalid original installation UUID")?;
        let binding = web_journal::read(&stage, id)?;
        if path != web_journal::binding_path(&binding)?
            || binding.target != target
            || binding.wait_pid != wait_pid
            || binding.relaunch != relaunch
            || binding.relaunch_if_running != relaunch_if_running
            || read_stage(product, &stage)?.release != binding.release
        {
            bail!("Original installation request target, options, or package mismatch");
        }
        if web_journal::projection(&binding)?["status"] != "accepted"
            || !web_journal::claim(&binding)?
        {
            println!("{}", web_journal::projection(&binding)?);
            return Ok(());
        }
        let result = apply_inner(product, &stage, target, wait_pid, relaunch).await;
        web_journal::finish(&binding, &result)?;
        println!("{}", web_journal::projection(&binding)?);
        return result;
    }
    let relaunch = relaunch
        || (relaunch_if_running
            && !matching_pids(target, installed_app(product, target)?.main)?.is_empty());
    let release = std::fs::read(stage.join("staged.json"))
        .ok()
        .and_then(|b| serde_json::from_slice::<Staged>(&b).ok())
        .map(|s| s.release);
    let result = apply_inner(product, stage, target, wait_pid, relaunch).await;
    if let Some(path) = receipt {
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        atomic_json(
            path,
            &serde_json::json!({"status":if result.is_ok(){"succeeded"}else{"failed"},"build":release.as_ref().map(|r|&r.build),"error":result.as_ref().err().map(|e|format!("{e:#}"))}),
        )?;
    }
    result
}

pub fn verify_stage_for(product: Product, stage: &Path) -> Result<()> {
    let staged = read_stage(product, stage)?;
    let package = stage.join("package.zip");
    if package.metadata()?.len() != staged.release.size || hash(&package)? != staged.release.sha256
    {
        bail!("Package is no longer valid");
    }
    let verification_dir = Cleanup(stage.join(format!("verify-only-{}", rand::random::<u64>())));
    let app = unpack_for(product, &package, &verification_dir.0)?;
    validate_app_for(product, &app, &staged.release)?;
    println!(
        "{}",
        serde_json::json!({"verified":true,"product":product.id(),"build":staged.release.build})
    );
    Ok(())
}

pub fn status_for(
    product: Product,
    original_stage: Option<&Path>,
    request: Option<&str>,
) -> Result<()> {
    if product != Product::Web {
        bail!("This query is for Web update stages");
    }
    let current = web_root().join("current.json");
    let stage = if let Some(stage) = original_stage {
        stage.to_path_buf()
    } else {
        if !current.exists() {
            println!("{}", serde_json::json!({"phase":"idle"}));
            return Ok(());
        }
        let pointer: serde_json::Value = serde_json::from_slice(&std::fs::read(current)?)?;
        PathBuf::from(pointer["stage"].as_str().context("Invalid update stage pointer")?)
    };
    let stage = stage.canonicalize()?;
    let id = if let Some(request) = request {
        Some(request.to_string())
    } else {
        web_journal::latest(&stage)?
    };
    let (release, installation) = if let Some(id) = id {
        let binding = web_journal::read(&stage, &id)?;
        (
            binding.release.clone(),
            Some(web_journal::projection(&binding)?),
        )
    } else {
        (read_stage(product, &stage)?.release, None)
    };
    if stage != web_root().join(&release.build) {
        bail!("Update stage path mismatch");
    }
    println!(
        "{}",
        serde_json::json!({"phase":"ready","stage":stage,"release":release,"installation":installation})
    );
    Ok(())
}

fn rejects_version_code(
    product: Product,
    product_id: &str,
    installed_code: u64,
    candidate_code: u64,
) -> bool {
    if product == Product::Native && product_id != "com.usetexo.app" {
        return false;
    }
    installed_code >= candidate_code
}

fn validate_remote_target_bundle(target: &Path, native_bundle: &str) -> Result<()> {
    let Some(name) = target.file_name().and_then(|n| n.to_str()) else {
        bail!("Target is not a Mac desktop client");
    };
    let allowed = if native_bundle == "Texo.app" {
        matches!(name, "Texo.app" | "ctx.app")
    } else {
        name == native_bundle
    };
    if !allowed {
        bail!("Target is an app on another release channel ({name}); the current client ({native_bundle}) will not overwrite a different channel");
    }
    Ok(())
}

pub async fn remote_update(name: &str, parent: Option<texo_proto::SessionId>) -> Result<()> {
    use base64::Engine as _;
    use texo_proto::{
        SessionKind,
        broker::{Request, Response},
    };
    let mut local = crate::client::Client::connect().await?;
    let Response::Remotes { remotes } = local.request(Request::ListRemotes).await? else {
        bail!("Invalid remote list");
    };
    let remote = remotes
        .into_iter()
        .find(|r| r.spec.name == name)
        .context("Remote machine not found")?;
    let host = remote
        .spec
        .host
        .strip_prefix("relay:")
        .context("Mac remote updates require a signed-in account connection")?;
    let info = crate::relay_client::info(host).await?;
    let bin = info.texo_bin.context("Target did not report an app path")?;
    let target = Path::new(&bin)
        .parent()
        .and_then(Path::parent)
        .and_then(Path::parent)
        .context("Target is not a Mac desktop client")?;
    if !target.is_absolute() || target.extension().is_none_or(|e| e != "app") {
        bail!("Target is not a Mac desktop client; use remote install for SSH Core");
    }
    validate_remote_target_bundle(target, NATIVE_BUNDLE)?;
    let manifest = manifest().await?;
    let encoded = base64::engine::general_purpose::STANDARD.encode(serde_json::to_vec(&manifest)?);
    if info.build.len() >= 7
        && manifest.releases.values().any(|release| {
            release.build.starts_with(&info.build)
                && info
                    .broker_build
                    .as_ref()
                    .is_some_and(|build| build.len() >= 7 && release.build.starts_with(build))
        })
    {
        println!("✓ Mac client on {name} is already on official version {}", info.build);
        return Ok(());
    }
    let receipt = Path::new(&info.texo_home)
        .join("updates")
        .join(format!("remote-{:016x}.json", rand::random::<u64>()));
    let mut client = crate::client::Client::connect_remote(name).await?;
    let Response::Session { session } = client
        .request_update_bootstrap(Request::CreateSession {
            kind: SessionKind::Terminal {
                command: vec![
                    "/bin/sh".into(),
                    "-c".into(),
                    "echo Install the new public build from GitHub Releases or source >&2\nexit 1\n".into(),
                    "texo-mac-update".into(),
                    encoded,
                    target.to_string_lossy().into(),
                    receipt.to_string_lossy().into(),
                    base().into(),
                ],
                cwd: PathBuf::from(&info.home),
                env: Default::default(),
                login: false,
                tmux: false,
            },
            title: Some("Update texo".into()),
            parent: parent.clone(),
        })
        .await?
    else {
        bail!("Cannot create remote update task");
    };
    let id = session.id.to_string();
    anyhow::ensure!(
        session.parent == parent,
        "Parent link for update session {id} not verified; update outcome unknown. Query the original session; do not replay"
    );
    println!("  Update session {id}; receipt {}", receipt.display());
    println!("→ {name}: downloading and updating Mac client…");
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
                let mut consumed = 0;
                while let Some((frame, n)) =
                    texo_proto::attach::HostFrame::decode(&pending[consumed..])?
                {
                    consumed += n;
                    match frame {
                        texo_proto::attach::HostFrame::Output(b)
                        | texo_proto::attach::HostFrame::Restore(b)
                        | texo_proto::attach::HostFrame::History(b) => {
                            out.write_all(&b).await?;
                            out.flush().await?;
                        }
                        texo_proto::attach::HostFrame::Exited { code } => {
                            if code != 0 {
                                bail!("Remote installer failed ({code}); previous version was unchanged or rolled back");
                            }
                            return Ok::<_, anyhow::Error>(());
                        }
                        _ => {}
                    }
                }
                pending.drain(..consumed);
            }
            Ok::<_, anyhow::Error>(())
        } else {
            Ok(())
        }
    };
    let completion = async {
        let mut url = reqwest::Url::parse("https://local/")?;
        url.set_path("/fsread");
        url.query_pairs_mut()
            .append_pair("path", &receipt.to_string_lossy());
        let deadline = tokio::time::Instant::now() + Duration::from_secs(1900);
        while tokio::time::Instant::now() < deadline {
            if let Ok((200, bytes)) = crate::relay_client::request(
                host,
                &format!("{}?{}", url.path(), url.query().unwrap_or("")),
            )
            .await
            {
                if let Ok(value) = serde_json::from_slice::<serde_json::Value>(&bytes) {
                    if let Some(text) = value["text"].as_str() {
                        if let Ok(receipt) = serde_json::from_str::<serde_json::Value>(text) {
                            if receipt["status"] != "failed" && receipt["status"] != "succeeded" {
                                tokio::time::sleep(Duration::from_secs(1)).await;
                                continue;
                            }
                            if let Ok(mut client) =
                                crate::client::Client::connect_remote(name).await
                            {
                                let _ = client
                                    .request(Request::CloseSession {
                                        session: session.id.clone(),
                                    })
                                    .await;
                            }
                            if receipt["status"] == "failed" {
                                bail!(
                                    "Remote update failed: {}",
                                    receipt["error"].as_str().unwrap_or("Check the target update log")
                                );
                            }
                            let build =
                                receipt["build"].as_str().context("Remote did not report an update version")?;
                            if !manifest.releases.values().any(|r| r.build == build) {
                                bail!("Remote update version is not in this manifest");
                            }
                            let info = crate::relay_client::info(host).await?;
                            if !build.starts_with(&info.build)
                                || !info
                                    .broker_build
                                    .as_ref()
                                    .is_some_and(|v| build.starts_with(v))
                            {
                                bail!("Remote update version has not been verified");
                            }
                            println!("✓ Mac client on {name} updated to {}", info.build);
                            return Ok(());
                        }
                    }
                }
            }
            tokio::time::sleep(Duration::from_secs(1)).await;
        }
        bail!("Update started, but target has not reconnected; keep the target Mac awake and retry verification")
    };
    let result = complete_while_streaming(progress, completion).await;
    if result
        .as_ref()
        .err()
        .is_some_and(|error| error.to_string().contains("installer failed"))
    {
        if let Ok(mut client) = crate::client::Client::connect_remote(name).await {
            let _ = client
                .request(Request::CloseSession {
                    session: session.id.clone(),
                })
                .await;
        }
    }
    result
}

/// A relay/PTY can remain open after the installer exits. The persisted result
/// and live version check are authoritative and must race progress, not follow EOF.
pub(crate) async fn complete_while_streaming<O, C>(progress: O, completion: C) -> Result<()>
where
    O: std::future::Future<Output = Result<()>>,
    C: std::future::Future<Output = Result<()>>,
{
    tokio::pin!(progress, completion);
    tokio::select! {
        result=&mut completion=>result,
        result=&mut progress=>{
            if let Err(error)=result {
                if error.to_string().contains("installer failed") {return Err(error);}
            }
            completion.await
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    #[test]
    #[cfg(target_os = "macos")]
    fn signed_legacy_install_migrates_and_failed_broker_verification_restores_original() {
        // Environment belongs to each subprocess, never to parallel cargo tests.
        for case in ["empty", "absent", "broker-failure", "migration-conflict"] {
            let home = tempfile::tempdir().unwrap();
            let out = Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "mac_update::tests::isolated_install_probe",
                    "--nocapture",
                ])
                .env("HOME", home.path())
                // This fixture exercises the external legacy migration in every build edition.
                .env("TEXO_HOME", home.path().join(".texo"))
                .env_remove("CTX_HOME")
                .env("TEXO_INSTALL_TEST_CASE", case)
                .output()
                .unwrap();
            assert!(
                out.status.success(),
                "{case}: {}\n{}",
                String::from_utf8_lossy(&out.stdout),
                String::from_utf8_lossy(&out.stderr)
            );
        }
    }

    #[test]
    #[cfg(target_os = "macos")]
    fn isolated_first_start_probe() {
        if std::env::var("TEXO_INSTALL_FIRST_START").as_deref() != Ok("1") {
            return;
        }
        // Same migration entry as prepareDataRoot, in the newly installed fixture.
        texo_storage::root_migration::prepare_environment().unwrap();
        let home = PathBuf::from(std::env::var_os("HOME").unwrap());
        assert_eq!(
            std::fs::read(home.join(".texo/record")).unwrap(),
            b"legacy data"
        );
        if !home.join("first-start-ok").exists() {
            assert!(std::fs::read_dir(&home).unwrap().flatten().any(|entry| {
                entry
                    .file_name()
                    .to_string_lossy()
                    .starts_with(".texo-update-old-")
                    && entry.path().join("Contents/MacOS/ctx").is_file()
            }));
        }
        std::fs::write(home.join("first-start-ok"), b"ok").unwrap();
    }

    #[tokio::test]
    #[cfg(target_os = "macos")]
    async fn isolated_install_probe() {
        use std::os::unix::fs::MetadataExt;
        let Ok(case) = std::env::var("TEXO_INSTALL_TEST_CASE") else {
            return;
        };
        let root = PathBuf::from(std::env::var_os("HOME").unwrap());
        let target = root.join("ctx.app");
        let candidate = root.join("candidate/Texo.app");
        let stage = root.join("stage");
        let backups = root.join(".texo/backups");
        let legacy = root.join(".ctx");
        std::fs::create_dir_all(legacy.join("run")).unwrap();
        std::fs::write(legacy.join("record"), b"legacy data").unwrap();
        std::fs::write(legacy.join("run/broker.lock"), b"").unwrap();
        let old_inode = std::fs::metadata(&legacy).unwrap().ino();
        if case != "migration-conflict" {
            let cached = legacy.join("updates").join("a".repeat(40));
            std::fs::create_dir_all(&cached).unwrap();
            std::fs::write(cached.join("package.zip"), b"locally prepared").unwrap();
            std::fs::write(cached.join("install.log"), b"original log").unwrap();
        }
        if case != "absent" {
            std::fs::create_dir(root.join(".texo")).unwrap();
        }
        if case == "migration-conflict" {
            std::fs::create_dir(&backups).unwrap();
            std::fs::write(backups.join("preexisting"), b"must remain").unwrap();
        }
        std::fs::create_dir_all(&stage).unwrap();
        let json =
            serde_json::json!({"home":"/tmp", "texo_home":"/tmp", "broker_socket":"/tmp/unused",
            "build":"aaaaaaa", "broker_build":"aaaaaaa"})
            .to_string();
        let source = root.join("fixture.c");
        let exe = root.join("fixture");
        let new_exe = root.join("new-fixture");
        // Legacy broker holds the real writer lock until apply sends SIGTERM.
        // The new executable runs the first-start Rust probe before remote-info.
        std::fs::write(
            &source,
            format!(
                r#"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/wait.h>
int main(int argc, char **argv) {{
    char path[4096];
#ifdef NEW_APP
    setenv("TEXO_INSTALL_FIRST_START", "1", 1);
    pid_t pid = fork();
    if (pid < 0) return 2;
    if (!pid) {{
        int fd = open("/dev/null", O_WRONLY);
        dup2(fd, STDOUT_FILENO);
        execl({test_exe}, "first-start", "--exact",
              "mac_update::tests::isolated_first_start_probe", "--nocapture", (char *)NULL);
        _exit(3);
    }}
    int status;
    if (waitpid(pid, &status, 0) < 0 || !WIFEXITED(status) || WEXITSTATUS(status)) return 4;
#else
    if (argc > 1 && !strcmp(argv[1], "--hold")) {{
        snprintf(path, sizeof(path), "%s/.ctx/run/broker.lock", getenv("HOME"));
        int fd = open(path, O_RDWR);
        if (fd < 0 || flock(fd, LOCK_EX | LOCK_NB)) {{ perror("broker.lock"); return 5; }}
        if (write(STDOUT_FILENO, "R", 1) != 1) return 6;
        for (;;) pause();
    }}
    snprintf(path, sizeof(path), "%s/.ctx/record", getenv("HOME"));
    FILE *data = fopen(path, "r"); if (!data) return 7; fclose(data);
    snprintf(path, sizeof(path), "%s/old-started", getenv("HOME"));
    FILE *f = fopen(path, "w"); if (!f) return 8; fclose(f);
#endif
    puts({json}); return 0;
}}
"#,
                test_exe = serde_json::to_string(&std::env::current_exe().unwrap()).unwrap(),
                json = serde_json::to_string(&json).unwrap()
            ),
        )
        .unwrap();
        for (binary, new) in [(&exe, false), (&new_exe, true)] {
            let mut command = Command::new("/usr/bin/clang");
            command.arg(&source).arg("-o").arg(binary);
            if new {
                command.arg("-DNEW_APP");
            }
            run(&mut command).unwrap();
        }
        for (app, id, main, cli, agent, version, key, code, binary) in [
            (
                &target,
                "com.usetexo.legacy",
                "Context",
                "ctx",
                "ctx-broker",
                "bbbbbbb",
                "CTXVersionCode",
                1,
                &exe,
            ),
            (
                &candidate,
                ID,
                "TexoApp",
                "texo",
                "texo-agent",
                "aaaaaaa",
                "TexoVersionCode",
                100,
                &new_exe,
            ),
        ] {
            let bin = app.join("Contents/MacOS");
            std::fs::create_dir_all(&bin).unwrap();
            for name in [main, cli, agent] {
                std::fs::copy(binary, bin.join(name)).unwrap();
            }
            std::fs::write(
                app.join("Contents/Info.plist"),
                format!(
                    r#"<?xml version="1.0"?><plist version="1.0"><dict>
                <key>CFBundleIdentifier</key><string>{id}</string>
                <key>CFBundleExecutable</key><string>{main}</string>
                <key>CFBundleVersion</key><string>{version}</string>
                <key>{key}</key><integer>{code}</integer></dict></plist>"#
                ),
            )
            .unwrap();
        }
        if case == "broker-failure" {
            // Signed failure exercises rollback after the real bundle swap.
            std::fs::write(root.join("failed.c"), "int main(void) { return 1; }\n").unwrap();
            run(Command::new("/usr/bin/clang")
                .arg(root.join("failed.c"))
                .arg("-o")
                .arg(candidate.join("Contents/MacOS/texo")))
            .unwrap();
        }
        let old_bytes = std::fs::read(target.join("Contents/MacOS/ctx")).unwrap();
        for name in ["TexoApp", "texo", "texo-agent"] {
            run(Command::new("/usr/bin/codesign")
                .args(["--force", "--sign", "-"])
                .arg(candidate.join("Contents/MacOS").join(name)))
            .unwrap();
        }
        run(Command::new("/usr/bin/codesign")
            .args(["--force", "--deep", "--sign", "-"])
            .arg(&candidate))
        .unwrap();
        let package = stage.join("package.zip");
        run(Command::new("/usr/bin/ditto")
            .args(["-c", "-k", "--norsrc", "--keepParent"])
            .arg(&candidate)
            .arg(&package))
        .unwrap();
        let mut release = release();
        release.arch = arch().into();
        release.url = format!("{}releases/{}/texo-{}.zip", base(), release.build, release.arch);
        release.min_system_version = "10.15".into();
        release.sha256 = hash(&package).unwrap();
        release.size = package.metadata().unwrap().len();
        atomic_json(
            &stage.join("staged.json"),
            &Staged {
                release,
                app: candidate,
                product: Product::Native,
            },
        )
        .unwrap();
        let mut broker = tokio::process::Command::new(target.join("Contents/MacOS/ctx-broker"))
            .arg("--hold")
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        // A newly built executable can spend seconds in macOS launch assessment.
        // The broker signals only after acquiring the legacy store's writer lock.
        let mut ready = broker.stdout.take().unwrap();
        let signal = tokio::time::timeout(Duration::from_secs(30), ready.read_u8())
            .await
            .expect("timed out waiting for the legacy broker to acquire its lock")
            .expect("legacy broker exited before reporting its lock");
        assert_eq!(signal, b'R');
        // Starting migration while the broker owns storage must be refused.
        if case != "migration-conflict" {
            assert!(texo_storage::root_migration::prepare_environment().is_err());
        }
        let receipt = stage.join("install.json");
        let result = apply_for(
            Product::Native,
            &stage,
            &target,
            None,
            false,
            false,
            Some(&receipt),
        )
        .await;
        assert!(
            !tokio::time::timeout(Duration::from_secs(2), broker.wait())
                .await
                .expect("installer did not stop the old broker")
                .unwrap()
                .success()
        );
        let receipt: serde_json::Value =
            serde_json::from_slice(&std::fs::read(receipt).unwrap()).unwrap();
        let new = root.join("Texo.app");
        if case == "migration-conflict" || case == "broker-failure" {
            let error = format!("{:#}", result.unwrap_err());
            assert_eq!(receipt["status"], "failed");
            assert_eq!(receipt["error"], error);
            assert!(
                root.join("old-started").exists(),
                "old broker was not restarted"
            );
            assert!(!new.exists());
            assert_eq!(
                std::fs::read(target.join("Contents/MacOS/ctx")).unwrap(),
                old_bytes
            );
            assert!(
                Command::new(target.join("Contents/MacOS/Context"))
                    .status()
                    .unwrap()
                    .success()
            );
            if case == "migration-conflict" {
                assert!(error.contains("New data root"), "{error}");
                assert!(std::fs::symlink_metadata(&legacy).unwrap().is_dir());
                assert_eq!(std::fs::metadata(&legacy).unwrap().ino(), old_inode);
                assert_eq!(
                    std::fs::read(legacy.join("record")).unwrap(),
                    b"legacy data"
                );
                assert_eq!(std::fs::read_dir(&legacy).unwrap().count(), 2);
                assert_eq!(std::fs::read_dir(&backups).unwrap().count(), 1);
                assert_eq!(
                    std::fs::read(backups.join("preexisting")).unwrap(),
                    b"must remain"
                );
                return;
            }
            assert!(error.contains("restored the previous version"), "{error}");
        } else {
            result.unwrap();
            assert_eq!(receipt["status"], "succeeded");
            assert!(!target.exists());
            assert_eq!(plist(&new, "CFBundleIdentifier").unwrap(), ID);
            assert!(root.join("first-start-ok").exists());
            // Exercise the App main executable as well as installer remote-info.
            assert!(
                Command::new(new.join("Contents/MacOS/TexoApp"))
                    .status()
                    .unwrap()
                    .success()
            );
        }
        assert_eq!(std::fs::read_link(&legacy).unwrap(), Path::new(".texo"));
        assert_eq!(
            std::fs::metadata(root.join(".texo")).unwrap().ino(),
            old_inode
        );
        assert!(!backups.exists());
        assert!(!std::fs::read_dir(&root).unwrap().flatten().any(|e| {
            e.file_name()
                .to_string_lossy()
                .starts_with(".texo-update-old-")
        }));
        // A remote or externally supplied stage remains the caller's responsibility.
        assert!(stage.join("package.zip").is_file());
        let cache = root.join(".texo/updates").join("a".repeat(40));
        assert_eq!(cache.join("package.zip").exists(), case == "broker-failure");
        assert!(cache.join("install.log").is_file());
    }
    #[test]
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    fn rollback_restores_old_bundle_even_when_new_bundle_cannot_be_deleted() {
        use std::os::unix::fs::PermissionsExt;
        for same_path in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let original = temp
                .path()
                .join(if same_path { "Texo.app" } else { "ctx.app" });
            let destination = temp.path().join("Texo.app");
            let incoming = temp.path().join("incoming");
            let previous = temp.path().join("previous");
            std::fs::create_dir(&original).unwrap();
            std::fs::write(original.join("binary"), b"old").unwrap();
            std::fs::create_dir_all(incoming.join("locked")).unwrap();
            std::fs::write(incoming.join("locked/binary"), b"new").unwrap();
            let swap = BundleSwap::install(&incoming, &original, &destination, &previous).unwrap();
            std::fs::set_permissions(
                destination.join("locked"),
                std::fs::Permissions::from_mode(0o500),
            )
            .unwrap();
            let result = swap.rollback();
            // Restore fixture permissions even if the regression is present.
            let failed = std::fs::read_dir(temp.path())
                .unwrap()
                .filter_map(Result::ok)
                .map(|entry| entry.path())
                .find(|path| {
                    path.file_name()
                        .unwrap()
                        .to_string_lossy()
                        .starts_with(".texo-update-failed-")
                });
            let locked = failed.as_ref().unwrap_or(&destination).join("locked");
            if locked.exists() {
                std::fs::set_permissions(&locked, std::fs::Permissions::from_mode(0o700)).unwrap();
            }
            assert!(result.is_ok(), "old bundle was not restored: {result:?}");
            assert_eq!(std::fs::read(original.join("binary")).unwrap(), b"old");
            assert!(!previous.exists());
            if !same_path {
                assert!(!destination.exists());
            }
            assert_eq!(
                std::fs::read(failed.unwrap().join("locked/binary")).unwrap(),
                b"new"
            );
        }
    }
    #[test]
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    fn legacy_bundle_swap_preserves_old_bytes_and_rolls_back_failed_verification() {
        for failure in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let old = temp.path().join("ctx.app");
            let new = temp.path().join("Texo.app");
            let incoming = temp.path().join("incoming");
            let previous = temp.path().join("previous");
            for (path, bytes) in [(&old, b"old"), (&incoming, b"new")] {
                std::fs::create_dir(path).unwrap();
                std::fs::write(path.join("binary"), bytes).unwrap();
            }
            let swap = BundleSwap::install(&incoming, &old, &new, &previous).unwrap();
            assert!(!old.exists());
            assert_eq!(std::fs::read(new.join("binary")).unwrap(), b"new");
            assert_eq!(std::fs::read(previous.join("binary")).unwrap(), b"old");
            if failure {
                swap.rollback().unwrap();
                assert!(!new.exists());
                assert_eq!(std::fs::read(old.join("binary")).unwrap(), b"old");
            }
        }
    }
    #[test]
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    fn migration_swap_failure_and_concurrent_destination_preserve_both_installs() {
        for collision in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let old = temp.path().join("ctx.app");
            let new = temp.path().join("Texo.app");
            let incoming = temp.path().join("incoming");
            let previous = temp.path().join("previous");
            std::fs::create_dir(&old).unwrap();
            std::fs::write(old.join("binary"), b"old").unwrap();
            if collision {
                std::fs::create_dir(&incoming).unwrap();
                // Empty destinations must also be protected by the atomic rename.
                std::fs::create_dir(&new).unwrap();
            }
            assert!(BundleSwap::install(&incoming, &old, &new, &previous).is_err());
            assert_eq!(std::fs::read(old.join("binary")).unwrap(), b"old");
            assert!(!previous.exists());
            assert_eq!(new.exists(), collision);
        }
    }
    #[test]
    #[cfg(target_os = "macos")]
    fn legacy_ctx_target_migrates_only_with_the_historical_identity() {
        let temp = tempfile::tempdir().unwrap();
        let app = temp.path().join("ctx.app");
        std::fs::create_dir_all(app.join("Contents/MacOS")).unwrap();
        for name in ["Context", "ctx", "ctx-broker"] {
            std::fs::write(app.join("Contents/MacOS").join(name), b"old").unwrap();
        }
        let info = app.join("Contents/Info.plist");
        let plist = r#"<?xml version="1.0"?><plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>com.usetexo.legacy</string>
            <key>CFBundleExecutable</key><string>Context</string>
            </dict></plist>"#;
        std::fs::write(&info, plist).unwrap();
        let old = installed_app(Product::Native, &app).unwrap();
        assert_eq!(old.destination, temp.path().join("Texo.app"));
        assert_eq!(old.main, "Contents/MacOS/Context");
        assert_eq!(old.cli, "Contents/MacOS/ctx");
        assert_eq!(old.broker, Some("Contents/MacOS/ctx-broker"));
        assert_eq!(old.version_key, "CTXVersionCode");
        assert!(installed_app(Product::Web, &app).is_err());
        std::fs::write(
            &info,
            plist.replace("com.usetexo.legacy", "foreign.app"),
        )
        .unwrap();
        assert!(installed_app(Product::Native, &app).is_err());
        std::fs::write(&info, plist).unwrap();
        let alias = temp.path().join("alias.app");
        std::os::unix::fs::symlink(&app, &alias).unwrap();
        assert!(installed_app(Product::Native, &alias).is_err());
        std::fs::create_dir(temp.path().join("Texo.app")).unwrap();
        assert!(installed_app(Product::Native, &app).is_err());
    }
    #[test]
    fn reused_core_reports_the_mac_product_version_only_after_exact_broker_match() {
        assert_eq!(
            product_versions(Some("new-app"), "same-core", Some("same-core".into())),
            ("new-app".into(), Some("new-app".into()))
        );
        assert_eq!(
            product_versions(Some("new-app"), "same-core", Some("new-app".into())),
            ("new-app".into(), Some("core-mismatch:new-app".into()))
        );
        assert_eq!(
            product_versions(Some("new-app"), "same-core", None),
            ("new-app".into(), None)
        );
        assert_eq!(
            product_versions(None, "core", Some("other-core".into())),
            ("core".into(), Some("other-core".into()))
        );
    }
    #[test]
    #[cfg(target_os = "macos")]
    fn updater_reads_product_version_from_bundle_instead_of_cached_core() {
        let temp = tempfile::tempdir().unwrap();
        let app = temp.path().join("Texo.app");
        let exe = app.join("Contents/MacOS/texo");
        std::fs::create_dir_all(exe.parent().unwrap()).unwrap();
        std::fs::write(&exe, "fixture").unwrap();
        let info = app.join("Contents/Info.plist");
        std::fs::write(
            &info,
            format!(
                r#"<?xml version="1.0"?><plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>{ID}</string>
            <key>CFBundleVersion</key><string>abcdef12</string>
            <key>TexoCoreBuildSHA</key><string>{}</string>
            <key>TexoVersionCode</key><integer>12345</integer>
            </dict></plist>"#,
                texo_proto::BUILD_SHA
            ),
        )
        .unwrap();
        assert_eq!(bundle_version_at(&exe), Some(("abcdef12".into(), 12345)));
        let original = std::fs::read_to_string(&info).unwrap();
        std::fs::write(&info, original.replace(texo_proto::BUILD_SHA, "wrong-core")).unwrap();
        assert_eq!(bundle_version_at(&exe), None);
        assert_eq!(bundle_version_at(&temp.path().join("standalone")), None);
    }
    #[tokio::test]
    async fn success_receipt_finishes_even_when_progress_never_closes() {
        let result = tokio::time::timeout(
            Duration::from_secs(1),
            complete_while_streaming(std::future::pending(), async { Ok(()) }),
        )
        .await;
        assert!(result.unwrap().is_ok());
    }
    #[tokio::test]
    async fn progress_eof_cannot_hide_a_failed_install_receipt() {
        let result = complete_while_streaming(async { Ok(()) }, async {
            tokio::time::sleep(Duration::from_millis(10)).await;
            bail!("receipt says install failed")
        })
        .await;
        assert!(
            result
                .unwrap_err()
                .to_string()
                .contains("receipt says install failed")
        );
    }
    #[tokio::test]
    async fn installer_exit_failure_does_not_wait_for_a_missing_receipt() {
        let result = tokio::time::timeout(
            Duration::from_secs(1),
            complete_while_streaming(async { bail!("installer failed (1)") }, std::future::pending()),
        )
        .await;
        assert!(
            result
                .unwrap()
                .unwrap_err()
                .to_string()
                .contains("installer failed")
        );
    }
    fn release() -> Release {
        Release {
            version_code: 100,
            version_name: "abcdef0".into(),
            build: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".into(),
            arch: "arm64".into(),
            url: format!("{}releases/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/texo-arm64.zip", base()),
            sha256: "a".repeat(64),
            size: 20,
            min_system_version: "14.4".into(),
            notes: "更新说明".into(),
        }
    }
    #[test]
    fn releases_bind_identity_architecture_and_download_source() {
        let r = release();
        r.validate().unwrap();
        let mut legacy = r.clone();
        legacy.url = legacy.url.replace(base(), "https://legacy.example.org/texo/macos/");
        assert!(legacy.validate().is_err());
        for (current, obsolete) in [
            ("releases/", "ctx/macos/releases/"),
            ("texo-arm64.zip", "ctx-arm64.zip"),
        ] {
            let mut old = r.clone();
            old.url = old.url.replace(current, obsolete);
            assert!(old.validate().is_err(), "{}", old.url);
        }
        for mutate in [0, 1, 2, 3, 4, 5] {
            let mut r = r.clone();
            match mutate {
                0 => r.url = "https://example.com/texo.zip".into(),
                1 => r.url += "?token=x",
                2 => r.size = MAX_ZIP + 1,
                3 => r.build = "xyz".into(),
                4 => r.arch = "universal".into(),
                _ => r.version_code = 0,
            };
            assert!(r.validate().is_err());
        }
        let mut manifest = Manifest {
            schema_version: 1,
            releases: HashMap::from([("x86_64".into(), r)]),
        };
        assert!(manifest.validate().is_err());
        manifest.releases.clear();
        assert!(manifest.validate().is_err());
    }
    #[test]
    fn system_versions_compare_numbers_and_fail_closed() {
        assert_eq!(configured_nonempty(Some("com.usetexo.app.dev"), "com.usetexo.app"), "com.usetexo.app.dev");
        assert_eq!(configured_nonempty(Some(""), "Texo.app"), "Texo.app");
        assert_eq!(configured_nonempty(None, "Texo.app"), "Texo.app");
        assert!(os_supported("14.4", "14.4.0"));
        assert!(os_supported("14.4", "26.0.1"));
        assert!(!os_supported("14.4", "14.3.9"));
        assert!(!os_supported("14.4", "unknown"));
        assert!(!os_supported("14.4.evil", "15.0"));
    }
    fn zip_with(path: &Path, name: &str, mode: u32, data: &[u8]) {
        let mut zip = zip::ZipWriter::new(std::fs::File::create(path).unwrap());
        let options = zip::write::SimpleFileOptions::default().unix_permissions(mode);
        zip.start_file(name, options).unwrap();
        zip.write_all(data).unwrap();
        zip.finish().unwrap();
    }
    #[test]
    fn framework_aliases_match_shared_security_vectors() {
        let cases: Vec<serde_json::Value> =
            serde_json::from_str(include_str!("../tests/fixtures/mac-framework-links.json"))
                .unwrap();
        for case in cases {
            assert_eq!(
                framework_link(
                    case["path"].as_str().unwrap(),
                    case["target"].as_str().unwrap()
                )
                .is_ok(),
                case["valid"].as_bool().unwrap(),
                "{case}"
            );
        }
    }
    fn framework_zip(path: &Path, reverse: bool, bad: Option<&str>) {
        let root = "Texo.app/Contents/Frameworks/X.framework";
        let mut entries = vec![
            (format!("{root}/Versions/A/X"), "binary", false),
            (
                format!("{root}/Versions/A/Resources/info"),
                "resource",
                false,
            ),
            (format!("{root}/Versions/Current"), "A", true),
            (
                format!("{root}/Resources"),
                "Versions/Current/Resources",
                true,
            ),
            (format!("{root}/X"), "Versions/Current/X", true),
        ];
        match bad {
            Some("escape") => entries[2].1 = "../../../../outside",
            Some("cycle") => entries[2].1 = "Current",
            Some("dangling") => {
                entries.remove(1);
            }
            Some("child") => entries.push((format!("{root}/Resources/child"), "bad", false)),
            Some("executable") => {
                entries.push(("Texo.app/Contents/MacOS/texo".into(), "../outside", true))
            }
            Some("duplicate") => entries.push((format!("{root}/Versions/A/Y"), "binary", false)),
            _ => {}
        }
        if reverse {
            entries.reverse();
        }
        let mut zip = zip::ZipWriter::new(std::fs::File::create(path).unwrap());
        let options = zip::write::SimpleFileOptions::default().unix_permissions(0o755);
        for (name, data, link) in entries {
            if link {
                zip.add_symlink(name, data, options).unwrap();
            } else {
                zip.start_file(name, options).unwrap();
                zip.write_all(data.as_bytes()).unwrap();
            }
        }
        zip.finish().unwrap();
        if bad == Some("duplicate") {
            // ZipWriter refuses duplicate names itself. Build the adversarial
            // fixture by replacing the equal-length local and central names.
            let mut bytes = std::fs::read(path).unwrap();
            let needle = format!("{root}/Versions/A/Y").into_bytes();
            for index in 0..=bytes.len() - needle.len() {
                if bytes[index..index + needle.len()] == needle {
                    bytes[index + needle.len() - 1] = b'X';
                }
            }
            std::fs::write(path, bytes).unwrap();
        }
    }
    #[test]
    fn framework_aliases_extract_after_regular_files_in_both_orders() {
        let temp = tempfile::tempdir().unwrap();
        let archive = temp.path().join("archive.zip");
        for reverse in [false, true] {
            framework_zip(&archive, reverse, None);
            let app = unpack(&archive, &temp.path().join("out")).unwrap();
            let framework = app.join("Contents/Frameworks/X.framework");
            assert_eq!(
                std::fs::read_link(framework.join("Versions/Current")).unwrap(),
                Path::new("A")
            );
            assert_eq!(
                std::fs::read_to_string(framework.join("Resources/info")).unwrap(),
                "resource"
            );
            assert_eq!(
                std::fs::read_to_string(framework.join("X")).unwrap(),
                "binary"
            );
            assert!(
                framework
                    .join("Resources")
                    .canonicalize()
                    .unwrap()
                    .starts_with(temp.path().canonicalize().unwrap())
            );
        }
    }
    #[test]
    fn unsafe_framework_archives_fail_before_touching_the_staging_directory() {
        let temp = tempfile::tempdir().unwrap();
        let archive = temp.path().join("archive.zip");
        let out = temp.path().join("out");
        std::fs::create_dir(&out).unwrap();
        std::fs::write(out.join("sentinel"), b"untouched").unwrap();
        for bad in [
            "escape",
            "cycle",
            "dangling",
            "child",
            "executable",
            "duplicate",
        ] {
            for reverse in [false, true] {
                framework_zip(&archive, reverse, Some(bad));
                assert!(unpack(&archive, &out).is_err(), "{bad} reverse={reverse}");
                assert_eq!(std::fs::read(out.join("sentinel")).unwrap(), b"untouched");
                assert!(!temp.path().join("outside").exists());
            }
        }
    }
    #[test]
    fn corrupt_or_traversing_archives_never_write_outside_staging() {
        let temp = tempfile::tempdir().unwrap();
        let zip = temp.path().join("archive.zip");
        let out = temp.path().join("out");
        zip_with(&zip, "../outside", 0o644, b"bad");
        assert!(unpack(&zip, &out).is_err());
        assert!(!temp.path().join("outside").exists());
        zip_with(&zip, "Texo.app/../outside", 0o644, b"bad");
        assert!(unpack(&zip, &out).is_err());
        zip_with(&zip, "other.app/Info.plist", 0o644, b"bad");
        assert!(unpack(&zip, &out).is_err());
        for old in ["ctx.app", "Context.app"] {
            zip_with(&zip, &format!("{old}/Contents/Info.plist"), 0o644, b"old");
            assert!(unpack(&zip, &out).is_err());
        }
        zip_with(&zip, "Texo.app/Contents/Info.plist", 0o644, b"texo-ok");
        assert_eq!(unpack(&zip, &out).unwrap(), out.join("Texo.app"));
        assert_eq!(
            std::fs::read(out.join("Texo.app/Contents/Info.plist")).unwrap(),
            b"texo-ok"
        );
    }

    #[tokio::test]
    async fn current_feed_never_falls_back() {
        for status in [200, 404, 500] {
            let candidate = release();
            let value = Manifest {
                schema_version: 1,
                releases: HashMap::from([(candidate.arch.clone(), candidate)]),
            };
            let body = serde_json::to_vec(&value).unwrap();
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let address = listener.local_addr().unwrap();
            let expected = vec!["/v2"];
            let server = tokio::spawn(async move {
                for (index, path) in expected.into_iter().enumerate() {
                    let (mut stream, _) = listener.accept().await.unwrap();
                    let mut request = Vec::new();
                    let mut byte = [0; 1];
                    while !request.ends_with(b"\r\n\r\n") {
                        stream.read_exact(&mut byte).await.unwrap();
                        request.push(byte[0]);
                    }
                    assert!(String::from_utf8_lossy(&request).starts_with(&format!("GET {path} ")));
                    let code = if index == 0 { status } else { 200 };
                    let data = if code == 200 {
                        body.as_slice()
                    } else {
                        b"unavailable"
                    };
                    stream.write_all(format!("HTTP/1.1 {code} response\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", data.len()).as_bytes()).await.unwrap();
                    stream.write_all(data).await.unwrap();
                }
                assert!(
                    tokio::time::timeout(Duration::from_millis(200), listener.accept())
                        .await
                        .is_err(),
                    "unexpected legacy-feed request after status {status}"
                );
            });
            let actual = manifest_at(&format!("http://{address}/v2")).await;
            assert_eq!(actual.is_ok(), status == 200);
            server.await.unwrap();
        }
    }

    #[tokio::test]
    async fn interrupted_download_resumes_at_the_exact_verified_offset() {
        let data = b"verified Mac package";
        let mut release = release();
        release.size = data.len() as u64;
        release.sha256 = format!("{:x}", Sha256::digest(data));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let server = tokio::spawn(async move {
            for attempt in 0..2 {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut request = Vec::new();
                let mut byte = [0; 1];
                while !request.ends_with(b"\r\n\r\n") {
                    stream.read_exact(&mut byte).await.unwrap();
                    request.push(byte[0]);
                }
                if attempt == 0 {
                    stream.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",data.len()).as_bytes()).await.unwrap();
                    stream.write_all(&data[..7]).await.unwrap();
                } else {
                    assert!(
                        String::from_utf8_lossy(&request)
                            .to_ascii_lowercase()
                            .contains("range: bytes=7-")
                    );
                    stream.write_all(format!("HTTP/1.1 206 Partial Content\r\nContent-Length: {}\r\nContent-Range: bytes 7-{}/{}\r\nConnection: close\r\n\r\n",data.len()-7,data.len()-1,data.len()).as_bytes()).await.unwrap();
                    stream.write_all(&data[7..]).await.unwrap();
                }
            }
        });
        let root = tempfile::tempdir().unwrap();
        let path = download_at(&release, root.path(), &format!("http://{address}/package"))
            .await
            .unwrap();
        assert_eq!(std::fs::read(path).unwrap(), data);
        server.await.unwrap();
    }

    #[tokio::test]
    async fn single_request_downloads_entire_package_before_the_final_digest_check() {
        let data: Vec<u8> = (0..1024 * 1024 + 17).map(|i| (i % 251) as u8).collect();
        let mut release = release();
        release.size = data.len() as u64;
        release.sha256 = format!("{:x}", Sha256::digest(&data));
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        let served = data.clone();
        let server = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            let mut byte = [0; 1];
            while !request.ends_with(b"\r\n\r\n") {
                stream.read_exact(&mut byte).await.unwrap();
                request.push(byte[0]);
            }
            assert!(
                !String::from_utf8_lossy(&request)
                    .to_ascii_lowercase()
                    .contains("range:")
            );
            stream.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", served.len()).as_bytes()).await.unwrap();
            stream.write_all(&served).await.unwrap();
        });
        let root = tempfile::tempdir().unwrap();
        let path = download_at(&release, root.path(), &format!("http://{address}/package"))
            .await
            .unwrap();
        assert_eq!(std::fs::read(path).unwrap(), data);
        server.await.unwrap();
    }

    #[test]
    fn remote_target_bundle_enforces_edition_isolation() {
        assert!(validate_remote_target_bundle(Path::new("/Applications/Texo.app"), "Texo.app").is_ok());
        assert!(validate_remote_target_bundle(Path::new("/Applications/ctx.app"), "Texo.app").is_ok());
        assert!(validate_remote_target_bundle(Path::new("/Applications/Texo-Dev.app"), "Texo.app").is_err());

        assert!(validate_remote_target_bundle(Path::new("/Applications/Texo-Dev.app"), "Texo-Dev.app").is_ok());
        assert!(validate_remote_target_bundle(Path::new("/Applications/Texo.app"), "Texo-Dev.app").is_err());
        assert!(validate_remote_target_bundle(Path::new("/Applications/ctx.app"), "Texo-Dev.app").is_err());
    }

    #[test]
    fn alternate_dev_bundle_tracks_channel_across_same_second_commits() {
        assert!(rejects_version_code(Product::Native, "com.usetexo.app", 100, 100));
        assert!(rejects_version_code(Product::Native, "com.usetexo.app", 101, 100));
        assert!(!rejects_version_code(Product::Native, "com.usetexo.app", 99, 100));
        assert!(!rejects_version_code(Product::Native, "com.usetexo.app.dev", 100, 100));
        assert!(!rejects_version_code(Product::Native, "com.usetexo.app.dev", 101, 100));
        assert!(rejects_version_code(Product::Web, "org.coai.texo.web", 100, 100));
    }

    #[test]
    fn prune_native_stages_removes_only_older_hex_build_dirs() {
        let temp = tempfile::tempdir().unwrap();
        let updates = temp.path();
        let keep = "b".repeat(40);
        let old1 = "a".repeat(40);
        let old2 = "0123456789abcdef0123456789abcdef01234567";
        let busy = updates.join("d".repeat(40));
        std::fs::create_dir_all(&busy).unwrap();
        let _preparing =
            lock_native_stage(&busy, rustix::fs::FlockOperation::LockExclusive).unwrap();
        std::fs::create_dir_all(updates.join(&keep)).unwrap();
        std::fs::create_dir_all(updates.join(&old1)).unwrap();
        std::fs::create_dir_all(updates.join(old2)).unwrap();
        std::fs::create_dir_all(updates.join("web")).unwrap();
        std::fs::create_dir_all(updates.join("not-a-sha")).unwrap();
        std::fs::write(updates.join("remote-123.json"), b"{}").unwrap();
        #[cfg(unix)]
        {
            let link_target = updates.join("symlink-target");
            std::fs::create_dir_all(&link_target).unwrap();
            let link_name = "c".repeat(40);
            std::os::unix::fs::symlink(&link_target, updates.join(&link_name)).unwrap();
        }

        prune_native_stages(updates, &keep);

        assert!(updates.join(&keep).is_dir());
        assert!(busy.is_dir());
        assert!(!updates.join(&old1).exists());
        assert!(!updates.join(old2).exists());
        assert!(updates.join("web").is_dir());
        assert!(updates.join("not-a-sha").is_dir());
        assert!(updates.join("remote-123.json").is_file());
        #[cfg(unix)]
        {
            let link_name = "c".repeat(40);
            assert!(std::fs::symlink_metadata(updates.join(link_name)).is_ok());
            assert!(updates.join("symlink-target").is_dir());
        }
    }

    #[test]
    fn verified_native_install_cleans_only_its_cached_payloads() {
        let temp = tempfile::tempdir().unwrap();
        let updates = temp.path();
        let build = "a".repeat(40);
        let stage = updates.join(&build);
        let future = updates.join("b".repeat(40));
        std::fs::create_dir_all(stage.join("unpacked")).unwrap();
        std::fs::write(stage.join("unpacked/App"), b"app").unwrap();
        std::fs::create_dir_all(&future).unwrap();
        std::fs::write(future.join("package.zip"), b"next").unwrap();
        for name in [
            "staged.json",
            "package.zip",
            "download.part",
            "installer-texo",
            "install.log",
        ] {
            std::fs::write(stage.join(name), b"fixture").unwrap();
        }
        for _ in 0..2 {
            clean_installed_native_stage(updates, &build).unwrap();
            assert_eq!(std::fs::read_dir(&stage).unwrap().count(), 1);
            assert!(stage.join("install.log").is_file());
            assert!(future.join("package.zip").is_file());
        }
        let linked = "c".repeat(40);
        std::os::unix::fs::symlink(&future, updates.join(&linked)).unwrap();
        assert!(clean_installed_native_stage(updates, &linked).is_err());
        std::os::unix::fs::symlink(&future, stage.join("unpacked")).unwrap();
        clean_installed_native_stage(updates, &build).unwrap();
        assert_eq!(std::fs::read(future.join("package.zip")).unwrap(), b"next");
    }

    #[test]
    #[cfg(target_os = "macos")]
    fn native_success_reclaims_only_its_own_historical_backups() {
        let temp = tempfile::tempdir().unwrap();
        let backups = temp.path();
        for (name, id) in [
            ("texo-before-update-200-34.app", ID),
            ("ctx-before-update-100-12.app", "com.usetexo.legacy"),
            ("texo-before-update-300-56.app", Product::Web.id()),
            ("texo-before-update-400-78.app", "com.usetexo.app.dev"),
            ("texo-before-update-500-manual.app", ID),
        ] {
            let contents = backups.join(name).join("Contents");
            std::fs::create_dir_all(&contents).unwrap();
            std::fs::write(contents.join("Info.plist"), format!(
                "<plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>{id}</string></dict></plist>"
            )).unwrap();
        }
        let link = backups.join("texo-before-update-600-90.app");
        std::os::unix::fs::symlink(backups.join("texo-before-update-500-manual.app"), &link)
            .unwrap();
        prune_old_backups(Product::Native, backups, 0, None);
        assert!(!backups.join("texo-before-update-200-34.app").exists());
        assert!(!backups.join("ctx-before-update-100-12.app").exists());
        assert!(backups.join("texo-before-update-300-56.app").is_dir());
        assert!(backups.join("texo-before-update-400-78.app").is_dir());
        assert!(backups.join("texo-before-update-500-manual.app").is_dir());
        assert!(link.is_symlink());
    }

    #[test]
    fn prune_old_backups_keeps_newest_and_ignores_unrelated_entries() {
        let temp = tempfile::tempdir().unwrap();
        let backups = temp.path();
        let b100 = backups.join("texo-before-update-100-1.app");
        let b200 = backups.join("texo-before-update-200-2.app");
        let b300 = backups.join("texo-before-update-300-3.app");
        let b400 = backups.join("texo-before-update-400-4.app");
        for dir in [&b100, &b200, &b300, &b400] {
            std::fs::create_dir_all(dir).unwrap();
        }
        std::fs::write(backups.join("preexisting"), b"must remain").unwrap();
        std::fs::create_dir_all(backups.join("custom-folder")).unwrap();

        prune_old_backups(Product::Web, backups, 2, Some(&b400));

        assert!(!b100.exists());
        assert!(!b200.exists());
        assert!(b300.is_dir());
        assert!(b400.is_dir());
        assert_eq!(std::fs::read(backups.join("preexisting")).unwrap(), b"must remain");
        assert!(backups.join("custom-folder").is_dir());
    }

    #[test]
    fn signer_policy_requires_developer_id_for_external_and_matches_running_team() {
        assert_eq!(
            resolve_signer_policy(true, Some(OFFICIAL_TEAM_ID)),
            SignerPolicy::DeveloperId {
                team_id: OFFICIAL_TEAM_ID.into(),
            }
        );
        assert_eq!(
            resolve_signer_policy(true, Some("ABCDE12345")),
            SignerPolicy::DeveloperId {
                team_id: "ABCDE12345".into(),
            }
        );
        assert_eq!(
            resolve_signer_policy(true, None),
            SignerPolicy::DeveloperId {
                team_id: OFFICIAL_TEAM_ID.into(),
            }
        );
        for invalid in ["", "not set", "short", "lowercase1", "FH7R635J\"2"] {
            assert_eq!(
                resolve_signer_policy(true, Some(invalid)),
                SignerPolicy::DeveloperId {
                    team_id: OFFICIAL_TEAM_ID.into(),
                },
                "invalid running team {invalid:?} must fall back to official team"
            );
        }
        assert_eq!(
            resolve_signer_policy(false, Some(OFFICIAL_TEAM_ID)),
            SignerPolicy::IntegrityOnly
        );
        assert_eq!(resolve_signer_policy(false, None), SignerPolicy::IntegrityOnly);
        assert_eq!(
            default_signer_policy_for(true, Product::Native),
            SignerPolicy::DeveloperId {
                team_id: OFFICIAL_TEAM_ID.into(),
            }
        );
        assert_eq!(
            default_signer_policy_for(false, Product::Native),
            SignerPolicy::IntegrityOnly
        );
    }

    #[test]
    fn developer_id_verification_accepts_expected_team_and_rejects_adhoc_foreign_and_non_dev_id() {
        let policy = SignerPolicy::DeveloperId {
            team_id: OFFICIAL_TEAM_ID.into(),
        };
        let valid_output = "\
Executable=/Applications/Texo.app/Contents/MacOS/TexoApp
Identifier=com.usetexo.app
CodeDirectory v=20500 size=139419 flags=0x10000(runtime) hashes=4346+7 location=embedded
Authority=Developer ID Application: Bizhi XIAO (FH7R635JZ2)
Authority=Developer ID Certification Authority
Authority=Apple Root CA
TeamIdentifier=FH7R635JZ2
";
        let mut seen_requirement = None;
        verify_bundle_signature_with(
            Path::new("/tmp/Texo.app"),
            true,
            &policy,
            |_path, deep, requirement| {
                assert!(deep);
                seen_requirement = requirement.map(str::to_string);
                Ok(())
            },
            |_path| Ok(parse_codesign_details(valid_output)),
        )
        .unwrap();
        let req = seen_requirement.expect("expected designated requirement");
        assert!(req.contains("anchor apple generic"));
        assert!(req.contains("field.1.2.840.113635.100.6.2.6"));
        assert!(req.contains("field.1.2.840.113635.100.6.1.13"));
        assert!(req.contains("subject.OU] = \"FH7R635JZ2\""));

        // Ad-hoc signature (TeamIdentifier=not set) must be rejected.
        let adhoc_output = "\
Executable=/tmp/Texo.app/Contents/MacOS/TexoApp
CodeDirectory v=20400 size=259 flags=0x2(adhoc) hashes=2+2 location=embedded
Signature=adhoc
TeamIdentifier=not set
";
        let err = verify_bundle_signature_with(
            Path::new("/tmp/Texo.app"),
            true,
            &policy,
            |_path, _deep, _req| Ok(()),
            |_path| Ok(parse_codesign_details(adhoc_output)),
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("ad-hoc"),
            "unexpected ad-hoc error: {err}"
        );

        // Missing TeamIdentifier without explicit Signature=adhoc must also be rejected.
        let missing_team_output = "\
Authority=Developer ID Application: Bizhi XIAO (FH7R635JZ2)
TeamIdentifier=not set
";
        let err = verify_bundle_signature_with(
            Path::new("/tmp/Texo.app"),
            true,
            &policy,
            |_path, _deep, _req| Ok(()),
            |_path| Ok(parse_codesign_details(missing_team_output)),
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("TeamIdentifier"),
            "unexpected missing-team error: {err}"
        );

        // Foreign Team ID must be rejected even with Developer ID Application authority.
        let foreign_output = "\
Authority=Developer ID Application: Foreign Corp (EVIL123456)
Authority=Developer ID Certification Authority
Authority=Apple Root CA
TeamIdentifier=EVIL123456
";
        let err = verify_bundle_signature_with(
            Path::new("/tmp/Texo.app"),
            true,
            &policy,
            |_path, _deep, _req| Ok(()),
            |_path| Ok(parse_codesign_details(foreign_output)),
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("TeamIdentifier mismatch")
                && err.to_string().contains("EVIL123456"),
            "unexpected foreign-team error: {err}"
        );

        // Non-Developer-ID authority must be rejected even when TeamIdentifier matches.
        let dev_cert_output = "\
Authority=Apple Development: Bizhi XIAO (FH7R635JZ2)
Authority=Apple Worldwide Developer Relations Certification Authority
Authority=Apple Root CA
TeamIdentifier=FH7R635JZ2
";
        let err = verify_bundle_signature_with(
            Path::new("/tmp/Texo.app"),
            true,
            &policy,
            |_path, _deep, _req| Ok(()),
            |_path| Ok(parse_codesign_details(dev_cert_output)),
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("Developer ID Application"),
            "unexpected non-developer-id error: {err}"
        );

        // Self-signed cert spoofing metadata text must still fail cryptographic -R verification.
        let err = verify_bundle_signature_with(
            Path::new("/tmp/Texo.app"),
            true,
            &policy,
            |_path, _deep, _req| bail!("test-requirement: code failed to satisfy specified code requirement(s)"),
            |_path| Ok(parse_codesign_details(valid_output)),
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("failed to satisfy"),
            "unexpected requirement failure: {err}"
        );

        // IntegrityOnly skips Developer ID inspection and calls verify without -R.
        let mut called_without_req = false;
        verify_bundle_signature_with(
            Path::new("/tmp/Texo.app"),
            true,
            &SignerPolicy::IntegrityOnly,
            |_path, deep, requirement| {
                assert!(deep);
                assert!(requirement.is_none());
                called_without_req = true;
                Ok(())
            },
            |_path| panic!("IntegrityOnly must not inspect Developer ID metadata"),
        )
        .unwrap();
        assert!(called_without_req);
    }

    #[test]
    #[cfg(target_os = "macos")]
    fn validate_app_enforces_developer_id_team_on_real_bundle_and_rejects_adhoc() {
        let temp = tempfile::tempdir().unwrap();
        let src = temp.path().join("stub.c");
        let stub = temp.path().join("stub");
        std::fs::write(&src, "int main(void) { return 0; }\n").unwrap();
        run(Command::new("/usr/bin/clang")
            .args(["-arch", arch(), "-mmacosx-version-min=10.15"])
            .arg(&src)
            .arg("-o")
            .arg(&stub))
        .unwrap();

        let app = temp.path().join("Texo.app");
        let macos = app.join("Contents/MacOS");
        std::fs::create_dir_all(&macos).unwrap();
        for name in ["TexoApp", "texo", "texo-agent"] {
            std::fs::copy(&stub, macos.join(name)).unwrap();
        }
        std::fs::write(
            app.join("Contents/Info.plist"),
            format!(
                r#"<?xml version="1.0"?><plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>{ID}</string>
            <key>CFBundleExecutable</key><string>TexoApp</string>
            <key>CFBundleVersion</key><string>aaaaaaa</string>
            <key>TexoVersionCode</key><integer>100</integer>
            </dict></plist>"#
            ),
        )
        .unwrap();
        for name in ["TexoApp", "texo", "texo-agent"] {
            run(Command::new("/usr/bin/codesign")
                .args(["--force", "--sign", "-"])
                .arg(macos.join(name)))
            .unwrap();
        }
        run(Command::new("/usr/bin/codesign")
            .args(["--force", "--deep", "--sign", "-"])
            .arg(&app))
        .unwrap();

        let mut rel = release();
        rel.arch = arch().into();
        rel.url = format!("{}releases/{}/texo-{}.zip", base(), rel.build, rel.arch);
        rel.min_system_version = "10.15".into();

        // Real macOS codesign inspection sees ad-hoc / no TeamIdentifier.
        let details = inspect_codesign_details(&app).unwrap();
        assert!(details.adhoc);
        assert_eq!(details.team_id, None);
        assert_eq!(developer_id_team_of(&app), None);

        // IntegrityOnly accepts the valid ad-hoc test fixture.
        validate_app_for_with_policy(
            Product::Native,
            &app,
            &rel,
            &SignerPolicy::IntegrityOnly,
        )
        .unwrap();

        // Official Developer ID policy rejects the real ad-hoc bundle end-to-end.
        let official_policy = SignerPolicy::DeveloperId {
            team_id: OFFICIAL_TEAM_ID.into(),
        };
        let err = validate_app_for_with_policy(
            Product::Native,
            &app,
            &rel,
            &official_policy,
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("ad-hoc"),
            "expected ad-hoc rejection, got: {err}"
        );

        // Injected verifier confirms full validate_app flow for legal, ad-hoc, and foreign teams.
        let legal_details = CodesignDetails {
            adhoc: false,
            team_id: Some(OFFICIAL_TEAM_ID.into()),
            authorities: vec![
                format!("Developer ID Application: Bizhi XIAO ({OFFICIAL_TEAM_ID})"),
                "Developer ID Certification Authority".into(),
                "Apple Root CA".into(),
            ],
        };
        validate_app_for_with_verifier(Product::Native, &app, &rel, |target, deep| {
            verify_bundle_signature_with(
                target,
                deep,
                &official_policy,
                |_p, _d, _req| Ok(()),
                |_p| Ok(legal_details.clone()),
            )
        })
        .unwrap();

        let foreign_details = CodesignDetails {
            adhoc: false,
            team_id: Some("FOREIGN123".into()),
            authorities: vec![
                "Developer ID Application: Foreign Inc (FOREIGN123)".into(),
                "Developer ID Certification Authority".into(),
                "Apple Root CA".into(),
            ],
        };
        let err = validate_app_for_with_verifier(Product::Native, &app, &rel, |target, deep| {
            verify_bundle_signature_with(
                target,
                deep,
                &official_policy,
                |_p, _d, _req| Ok(()),
                |_p| Ok(foreign_details.clone()),
            )
        })
        .unwrap_err();
        assert!(
            err.to_string().contains("TeamIdentifier mismatch"),
            "expected foreign team rejection, got: {err}"
        );
    }
}

#[cfg(test)]
#[path = "mac_update_web_tests.rs"]
mod web_tests;
