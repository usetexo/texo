//! Content-addressed plugins and a small open registry format. Installation never executes hooks.
use crate::config::{Config, Hook, LspConfig, McpConfig};
use anyhow::{Context, Result, bail};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Manifest {
    name: String,
    version: String,
    description: String,
    #[serde(default)]
    skills: Vec<String>,
    #[serde(default)]
    mcp_servers: BTreeMap<String, McpConfig>,
    #[serde(default)]
    lsp_servers: BTreeMap<String, LspConfig>,
    #[serde(default)]
    hooks: BTreeMap<String, Vec<Hook>>,
    #[serde(default)]
    executables: Vec<String>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Bundle {
    format: u32,
    manifest: Manifest,
    files: BTreeMap<String, String>,
}
fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 64
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}
fn relative(raw: &str) -> Result<PathBuf> {
    let path = Path::new(raw);
    if raw.is_empty()
        || path
            .components()
            .any(|c| !matches!(c, std::path::Component::Normal(_)))
    {
        bail!("Plugin paths must be relative without traversal");
    }
    Ok(path.into())
}
fn base() -> Result<PathBuf> {
    Ok(
        PathBuf::from(std::env::var_os("HOME").context("HOME required")?)
            .join(".config/texo-agent/plugins"),
    )
}
async fn source(url: &str) -> Result<Vec<u8>> {
    if url.starts_with("https://") || url.starts_with("http://") {
        let response = crate::oauth::client()?
            .get(crate::oauth::endpoint(url)?)
            .send()
            .await?;
        if !response.status().is_success() {
            bail!("Plugin source returned HTTP {}", response.status());
        }
        crate::oauth::bytes(response, 16 * 1024 * 1024).await
    } else {
        let file = std::fs::File::open(url)?;
        if file.metadata()?.len() > 16 * 1024 * 1024 {
            bail!("Plugin source exceeds 16 MiB");
        }
        Ok(std::fs::read(url)?)
    }
}
pub async fn search(registry: &str, query: &str) -> Result<Value> {
    let registry: Value = serde_json::from_slice(&source(registry).await?)?;
    let entries = registry["plugins"]
        .as_array()
        .context("Registry requires plugins array")?;
    Ok(
        json!({"plugins":entries.iter().filter(|p|p["name"].as_str().unwrap_or("").contains(query) || p["description"].as_str().unwrap_or("").contains(query)).collect::<Vec<_>>()}),
    )
}
pub async fn install(registry: &str, name: &str) -> Result<Value> {
    if !valid_name(name) {
        bail!("Invalid plugin name");
    }
    let entries = search(registry, "").await?;
    let matches = entries["plugins"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|p| p["name"] == name)
        .collect::<Vec<_>>();
    if matches.len() != 1 {
        bail!("Plugin must occur exactly once in registry");
    }
    let entry = matches[0];
    let raw = source(
        entry["url"]
            .as_str()
            .context("Plugin requires an absolute URL or local bundle path")?,
    )
    .await?;
    let hash = format!("{:x}", Sha256::digest(&raw));
    if entry["sha256"] != hash {
        bail!("Plugin SHA-256 mismatch; nothing installed");
    }
    let bundle: Bundle = serde_json::from_slice(&raw)?;
    if bundle.format != 1
        || bundle.manifest.name != name
        || entry["version"] != bundle.manifest.version
    {
        bail!("Plugin identity/version does not match registry");
    }
    if bundle.files.len() > 1000 {
        bail!("Plugin has more than 1000 files");
    }
    let mut decoded = vec![];
    let mut total = 0;
    for (name, encoded) in &bundle.files {
        let path = relative(name)?;
        if matches!(
            name.as_str(),
            "plugin.json" | "receipt.json" | "artifact.json"
        ) {
            bail!("Reserved plugin filename");
        }
        let bytes = STANDARD.decode(encoded)?;
        total += bytes.len();
        if total > 12 * 1024 * 1024 {
            bail!("Plugin contents exceed 12 MiB");
        }
        decoded.push((path, bytes));
    }
    let parent = base()?.join(name);
    std::fs::create_dir_all(&parent)?;
    let destination = parent.join(&hash);
    if !destination.exists() {
        let stage = tempfile::Builder::new()
            .prefix(".install-")
            .tempdir_in(&parent)?;
        for (path, bytes) in decoded {
            let path = stage.path().join(path);
            std::fs::create_dir_all(path.parent().unwrap())?;
            std::fs::write(path, bytes)?;
        }
        for file in &bundle.manifest.executables {
            let path = relative(file)?;
            if !bundle.files.contains_key(file) {
                bail!("Executable missing from plugin bundle");
            }
            std::fs::set_permissions(
                stage.path().join(path),
                std::fs::Permissions::from_mode(0o755),
            )?;
        }
        std::fs::write(stage.path().join("artifact.json"), &raw)?;
        std::fs::write(
            stage.path().join("plugin.json"),
            serde_json::to_vec_pretty(&bundle.manifest)?,
        )?;
        std::fs::write(
            stage.path().join("receipt.json"),
            serde_json::to_vec(
                &json!({"registry":registry,"sha256":hash,"version":bundle.manifest.version}),
            )?,
        )?;
        std::fs::rename(stage.path(), &destination)?;
    }
    verify(&destination)?;
    Ok(
        json!({"installed":destination,"version":bundle.manifest.version,"sha256":hash,"enabled":false,"next":"Review plugin.json, then add this exact directory to the plugins array in your private configuration. Updates never change an enabled version automatically."}),
    )
}
pub fn list() -> Result<Value> {
    let root = base()?;
    let mut plugins = vec![];
    if root.exists() {
        for entry in std::fs::read_dir(root)? {
            let entry = entry?;
            if !entry.file_type()?.is_dir() {
                continue;
            }
            for version in std::fs::read_dir(entry.path())? {
                let version = version?;
                let path = version.path();
                if path.join("receipt.json").is_file() {
                    plugins.push(json!({"path":path,"receipt":serde_json::from_slice::<Value>(&std::fs::read(path.join("receipt.json"))?)?}));
                }
            }
        }
    }
    Ok(json!({"plugins":plugins}))
}
pub fn configure(config_path: Option<&Path>, plugin: &Path, enabled: bool) -> Result<()> {
    use std::{io::Write, os::unix::fs::OpenOptionsExt};
    let default = base()?
        .parent()
        .context("Invalid config root")?
        .join("config.json");
    let path = config_path.unwrap_or(&default);
    let parent = path.parent().context("Invalid config path")?;
    std::fs::create_dir_all(parent)?;
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(path.with_extension("lock"))?;
    lock.try_lock()
        .context("Configuration is being changed by another process")?;
    let original = match std::fs::read(path) {
        Ok(bytes) => bytes,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => b"{}".to_vec(),
        Err(e) => return Err(e.into()),
    };
    let mut config: Config = serde_json::from_slice(&original)?;
    let selected = if enabled {
        plugin.canonicalize()?
    } else {
        plugin.canonicalize().unwrap_or_else(|_| plugin.into())
    };
    let manifest = if enabled {
        if selected.join("receipt.json").exists() {
            verify(&selected)?;
        }
        Some(serde_json::from_slice::<Manifest>(&std::fs::read(
            selected.join("plugin.json"),
        )?)?)
    } else {
        None
    };
    config.plugins.retain(|previous| {
        let previous = previous.canonicalize().unwrap_or_else(|_| previous.clone());
        if previous == selected {
            return false;
        }
        // Explicitly enabling a new version replaces the old version of that plugin.
        !manifest.as_ref().is_some_and(|current| {
            std::fs::read(previous.join("plugin.json"))
                .ok()
                .and_then(|b| serde_json::from_slice::<Manifest>(&b).ok())
                .is_some_and(|old| old.name == current.name)
        })
    });
    if enabled {
        config.plugins.push(selected);
    }
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    temp.as_file()
        .set_permissions(std::fs::Permissions::from_mode(0o600))?;
    temp.write_all(&serde_json::to_vec_pretty(&config)?)?;
    temp.as_file().sync_all()?;
    if path.exists() && std::fs::read(path)? != original {
        bail!("Configuration changed while editing; retry");
    }
    temp.persist(path).map_err(|e| e.error)?;
    println!(
        "{}",
        json!({"enabled":enabled,"config":path,"restart_required":true})
    );
    Ok(())
}
pub fn uninstall(name: &str, hash: &str) -> Result<()> {
    if !valid_name(name) || hash.len() != 64 || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("Invalid plugin identity");
    }
    let path = base()?.join(name).join(hash);
    if path.is_symlink() {
        bail!("Plugin directory must not be a symlink");
    }
    if path.exists() {
        std::fs::remove_dir_all(path)?;
    }
    Ok(())
}
pub fn pack(directory: &Path, output: &Path) -> Result<()> {
    let root = directory.canonicalize()?;
    let manifest: Manifest = serde_json::from_slice(&std::fs::read(root.join("plugin.json"))?)?;
    if !valid_name(&manifest.name) {
        bail!("Invalid plugin name");
    }
    let mut files = BTreeMap::new();
    let mut pending = vec![root.clone()];
    let mut total = 0;
    while let Some(dir) = pending.pop() {
        for entry in std::fs::read_dir(dir)? {
            let entry = entry?;
            let path = entry.path();
            let meta = entry.metadata()?;
            if entry.file_type()?.is_symlink() {
                bail!("Plugin bundles cannot contain symlinks");
            }
            let name = path
                .strip_prefix(&root)?
                .to_str()
                .context("Plugin paths must be UTF-8")?;
            if name == "plugin.json"
                || name == "receipt.json"
                || name == "artifact.json"
                || name.starts_with(".git/")
                || name == ".git"
            {
                continue;
            }
            if meta.is_dir() {
                pending.push(path);
            } else if meta.is_file() {
                total += meta.len();
                if total > 12 * 1024 * 1024 || files.len() >= 1000 {
                    bail!("Plugin bundle limit exceeded");
                }
                files.insert(name.to_owned(), STANDARD.encode(std::fs::read(path)?));
            }
        }
    }
    let bundle = Bundle {
        format: 1,
        manifest,
        files,
    };
    let raw = serde_json::to_vec(&bundle)?;
    std::fs::write(output, &raw)?;
    println!(
        "{}",
        json!({"sha256":format!("{:x}",Sha256::digest(&raw)),"name":bundle.manifest.name,"version":bundle.manifest.version,"path":output})
    );
    Ok(())
}
pub fn apply(config: &mut Config) -> Result<()> {
    for root in config.plugins.clone() {
        let root = root.canonicalize()?;
        if root.join("receipt.json").exists() {
            verify(&root)?;
        }
        let raw = std::fs::read(root.join("plugin.json"))?;
        if raw.len() > 256 * 1024 {
            bail!("Plugin manifest exceeds size limit");
        }
        let manifest: Manifest = serde_json::from_slice(&raw)?;
        if !valid_name(&manifest.name) {
            bail!("Invalid enabled plugin name");
        }
        for directory in manifest.skills {
            let path = root.join(relative(&directory)?).canonicalize()?;
            if !path.starts_with(&root) {
                bail!("Plugin skill path escaped plugin directory");
            }
            config.skill_dirs.push(path);
        }
        let expand = |text: &str| text.replace("${PLUGIN_ROOT}", &root.to_string_lossy());
        for (name, mut mcp) in manifest.mcp_servers {
            let key = format!("{}_{}", manifest.name.replace('-', "_"), name);
            if config.mcp_servers.contains_key(&key) {
                bail!("Duplicate plugin MCP server {key}");
            }
            mcp.command = expand(&mcp.command);
            mcp.args = mcp.args.iter().map(|s| expand(s)).collect();
            config.mcp_servers.insert(key, mcp);
        }
        for (name, mut lsp) in manifest.lsp_servers {
            let key = format!("{}_{}", manifest.name, name);
            if config.lsp_servers.contains_key(&key) {
                bail!("Duplicate plugin LSP server");
            }
            lsp.command = expand(&lsp.command);
            lsp.args = lsp.args.iter().map(|s| expand(s)).collect();
            config.lsp_servers.insert(key, lsp);
        }
        for (phase, hooks) in manifest.hooks {
            for mut hook in hooks {
                hook.command = expand(&hook.command);
                config.hooks.entry(phase.clone()).or_default().push(hook);
            }
        }
    }
    config.plugins.clear();
    // Plugins execute only because the user explicitly enabled their exact directory.
    Ok(())
}
fn verify(root: &Path) -> Result<()> {
    let canonical = root.canonicalize()?;
    let root = canonical.as_path();
    let raw = std::fs::read(root.join("artifact.json"))?;
    let receipt: Value = serde_json::from_slice(&std::fs::read(root.join("receipt.json"))?)?;
    let hash = format!("{:x}", Sha256::digest(&raw));
    if receipt["sha256"] != hash || root.file_name().and_then(|p| p.to_str()) != Some(&hash) {
        bail!("Installed plugin integrity mismatch");
    }
    let bundle: Bundle = serde_json::from_slice(&raw)?;
    let actual: Value = serde_json::from_slice(&std::fs::read(root.join("plugin.json"))?)?;
    if actual != serde_json::to_value(&bundle.manifest)? {
        bail!("Installed plugin manifest was modified");
    }
    let mut pending = vec![root.to_path_buf()];
    while let Some(dir) = pending.pop() {
        for entry in std::fs::read_dir(dir)? {
            let entry = entry?;
            let path = entry.path();
            let kind = entry.file_type()?;
            if kind.is_symlink() {
                bail!("Installed plugin contains a symlink");
            }
            if kind.is_dir() {
                pending.push(path);
                continue;
            }
            let name = path
                .strip_prefix(root)?
                .to_str()
                .context("Non-UTF8 plugin path")?
                .to_owned();
            if !matches!(
                name.as_str(),
                "plugin.json" | "receipt.json" | "artifact.json"
            ) && !bundle.files.contains_key(&name)
            {
                bail!("Installed plugin contains an unlisted file: {name}");
            }
        }
    }
    for (file, data) in bundle.files {
        let path = root.join(relative(&file)?);
        if path.is_symlink()
            || !path.canonicalize()?.starts_with(root)
            || std::fs::read(path)? != STANDARD.decode(data)?
        {
            bail!("Installed plugin file was modified: {file}");
        }
    }
    Ok(())
}
