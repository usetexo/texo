//! One journal under the original CLI stage. Accepted input, apply claim and
//! terminal result are immutable; install.json is only a latest-request pointer.
use super::*;
use std::io::Write;
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Binding {
    pub format: u32,
    pub product: Product,
    pub request: String,
    pub stage: PathBuf,
    pub target: PathBuf,
    pub release: Release,
    pub wait_pid: Option<u32>,
    pub relaunch: bool,
    pub relaunch_if_running: bool,
    pub retry_of: Option<String>,
}
#[derive(Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Terminal {
    format: u32,
    binding_sha256: String,
    status: String,
    error: Option<String>,
}
#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Pointer {
    format: u32,
    request: String,
}
fn directory(stage: &Path, request: &str) -> Result<PathBuf> {
    if !valid_request(request) {
        bail!("Invalid installation request UUID");
    }
    Ok(stage.join("install-requests").join(request))
}
fn digest(binding: &Binding) -> Result<String> {
    Ok(format!(
        "{:x}",
        Sha256::digest(serde_json::to_vec(binding)?)
    ))
}
fn publish_once(path: &Path, value: &impl Serialize) -> Result<()> {
    let temp = path.with_extension(format!("{}.new", rand::random::<u64>()));
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temp)?;
    file.write_all(&serde_json::to_vec(value)?)?;
    file.sync_all()?;
    drop(file);
    // hard_link publishes an already synced regular file atomically and never
    // replaces an existing accepted input or terminal result.
    let result = std::fs::hard_link(&temp, path);
    let _ = std::fs::remove_file(&temp);
    result?;
    std::fs::File::open(path.parent().context("Invalid receipt directory")?)?.sync_all()?;
    Ok(())
}
pub(super) fn admission_lock(stage: &Path) -> Result<std::fs::File> {
    let file = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(stage.join(".install-admission.lock"))?;
    rustix::fs::flock(&file, rustix::fs::FlockOperation::NonBlockingLockExclusive)
        .context("Installation request is being admitted; check the original receipt")?;
    Ok(file)
}
pub(super) fn binding_path(binding: &Binding) -> Result<PathBuf> {
    Ok(directory(&binding.stage, &binding.request)?.join("binding.json"))
}
pub(super) fn read(stage: &Path, request: &str) -> Result<Binding> {
    let binding: Binding = serde_json::from_slice(&std::fs::read(
        directory(stage, request)?.join("binding.json"),
    )?)?;
    if binding.format != 1
        || binding.product != Product::Web
        || binding.stage != stage
        || binding.request != request
        || !binding.target.is_absolute()
        || binding.relaunch_if_running
    {
        bail!("Original installation request identity or options do not match");
    }
    binding.release.validate_for(Product::Web)?;
    Ok(binding)
}
pub(super) fn projection(binding: &Binding) -> Result<serde_json::Value> {
    let result = directory(&binding.stage, &binding.request)?.join("result.json");
    let terminal: Option<Terminal> = if result.exists() {
        Some(serde_json::from_slice(&std::fs::read(result)?)?)
    } else {
        None
    };
    if terminal.as_ref().is_some_and(|r| {
        r.format != 1
            || digest(binding).ok().as_deref() != Some(&r.binding_sha256)
            || !matches!(r.status.as_str(), "succeeded" | "failed")
    }) {
        bail!("Original installation terminal state does not match the request");
    }
    Ok(
        serde_json::json!({"status":terminal.as_ref().map(|r|r.status.as_str()).unwrap_or("accepted"),"request":binding.request,"build":binding.release.build,"product":Product::Web.id(),"binding":binding,"error":terminal.as_ref().and_then(|r|r.error.as_ref()),"retryable":terminal.as_ref().is_some_and(|r|r.status=="failed")}),
    )
}
pub(super) fn latest(stage: &Path) -> Result<Option<String>> {
    let path = stage.join("install.json");
    if !path.exists() {
        // A crash between the immutable reservation and pointer publication
        // must not hide an accepted request or let a new UUID replay it.
        let journals = stage.join("install-requests");
        if !journals.exists() {
            return Ok(None);
        }
        let mut all = Vec::new();
        let mut unresolved = Vec::new();
        for entry in std::fs::read_dir(journals)? {
            let entry = entry?;
            let id = entry
                .file_name()
                .into_string()
                .map_err(|_| anyhow::anyhow!("Invalid installation UUID"))?;
            let b = read(stage, &id)?;
            if projection(&b)?["status"] != "failed" {
                unresolved.push(id.clone());
            }
            all.push(id);
        }
        if unresolved.len() == 1 {
            return Ok(unresolved.pop());
        }
        if unresolved.is_empty() && all.len() == 1 {
            return Ok(all.pop());
        }
        if all.is_empty() {
            return Ok(None);
        }
        bail!("Installation pointer not confirmed; original journal retained");
    }
    let pointer: Pointer =
        serde_json::from_slice(&std::fs::read(path)?).context("Previous installation record retained; check the original request")?;
    if pointer.format != 2 || !valid_request(&pointer.request) {
        bail!("Invalid installation pointer");
    }
    Ok(Some(pointer.request))
}
/// Called under the short-lived FD admission lock. A new UUID never inherits
/// another request's acceptance; explicit retry references the exact failed one.
pub(super) fn reserve(binding: &Binding) -> Result<bool> {
    let dir = directory(&binding.stage, &binding.request)?;
    if dir.exists() {
        let original = read(&binding.stage, &binding.request)?;
        if original != *binding {
            bail!("Installation UUID is already bound to a different target, options, or package");
        }
        return Ok(false);
    }
    let current = latest(&binding.stage)?;
    match (&current, &binding.retry_of) {
        (None, None) => {}
        (Some(current), Some(previous)) if current == previous => {
            let original = read(&binding.stage, current)?;
            if original.target != binding.target || original.release != binding.release {
                bail!("Retry target or package does not match the original failed request");
            }
            if projection(&original)?["status"] != "failed" {
                bail!("Original installation has not definitively failed; check the original request");
            }
        }
        _ => bail!("New installation UUID must explicitly reference the current failed request"),
    }
    let journals = binding.stage.join("install-requests");
    if journals.exists() {
        for entry in std::fs::read_dir(&journals)? {
            let entry = entry?;
            if !entry.file_type()?.is_dir() {
                bail!("Installation journal contains unknown records");
            }
            let id = entry
                .file_name()
                .into_string()
                .map_err(|_| anyhow::anyhow!("Invalid installation UUID"))?;
            let original = read(&binding.stage, &id)?;
            if projection(&original)?["status"] != "failed" {
                bail!("Original installation outcome not confirmed; cannot start another installation request");
            }
        }
    }
    std::fs::create_dir_all(&journals)?;
    std::fs::set_permissions(&journals, std::fs::Permissions::from_mode(0o700))?;
    std::fs::File::open(&binding.stage)?.sync_all()?;
    std::fs::create_dir(&dir)?;
    std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))?;
    std::fs::File::open(&journals)?.sync_all()?;
    publish_once(&dir.join("binding.json"), binding)?;
    atomic_json(
        &binding.stage.join("install.json"),
        &Pointer {
            format: 2,
            request: binding.request.clone(),
        },
    )?;
    Ok(true)
}
/// This durable claim is never removed or reclaimed, even after process death.
/// Only its first holder can call the installation engine and publish a result.
pub(super) fn claim(binding: &Binding) -> Result<bool> {
    let path = directory(&binding.stage, &binding.request)?.join("apply.claim");
    match publish_once(
        &path,
        &serde_json::json!({"bindingSHA256":digest(binding)?,"pid":std::process::id()}),
    ) {
        Ok(()) => Ok(true),
        Err(error)
            if error
                .downcast_ref::<std::io::Error>()
                .is_some_and(|e| e.kind() == std::io::ErrorKind::AlreadyExists) =>
        {
            Ok(false)
        }
        Err(error) => Err(error),
    }
}
pub(super) fn finish(binding: &Binding, result: &Result<()>) -> Result<()> {
    publish_once(
        &directory(&binding.stage, &binding.request)?.join("result.json"),
        &Terminal {
            format: 1,
            binding_sha256: digest(binding)?,
            status: if result.is_ok() {
                "succeeded"
            } else {
                "failed"
            }
            .into(),
            error: result.as_ref().err().map(|e| format!("{e:#}")),
        },
    )
}
