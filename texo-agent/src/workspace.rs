//! Content-addressed checkpoints for explicit file edits, plus scoped refactor transactions.
//! Checkpoints belong to the editing session; arbitrary commands never scan the workspace.
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{File, OpenOptions},
    io::{Read, Seek, Write},
    os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt},
    path::{Component, Path, PathBuf},
};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind")]
pub enum Entry {
    File { hash: String, mode: u32 },
    Directory { mode: u32 },
    Symlink { target: PathBuf },
    Special { file_type: u32 },
}
pub type Tree = BTreeMap<PathBuf, Entry>;
pub type Changes = BTreeMap<PathBuf, Option<Entry>>;
#[derive(Clone, Default, Serialize, Deserialize)]
pub struct Plan {
    pub before: Changes,
    pub after: Changes,
}
#[derive(Serialize, Deserialize)]
struct Record {
    owners: Vec<String>,
    plan: Plan,
    #[serde(default)]
    reverted: bool,
}
#[derive(Serialize, Deserialize)]
struct Pending {
    owners: Vec<String>,
    before: Tree,
    files: Vec<PathBuf>,
}

pub fn private_dir(path: &Path) -> Result<()> {
    std::fs::create_dir_all(path)?;
    if std::fs::symlink_metadata(path)?.file_type().is_symlink() {
        bail!("Journal directory must not be a symlink");
    }
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o700))?;
    Ok(())
}
pub fn journal(root: &Path) -> Result<PathBuf> {
    let home =
        PathBuf::from(std::env::var_os("HOME").context("HOME required for workspace journal")?);
    let dir = home.join(".config/texo-agent/workspaces").join(format!(
        "{:x}",
        Sha256::digest(root.as_os_str().as_encoded_bytes())
    ));
    private_dir(&dir)?;
    private_dir(&dir.join("blobs"))?;
    private_dir(&dir.join("records"))?;
    Ok(dir.canonicalize()?)
}
pub fn save<T: Serialize>(path: &Path, value: &T) -> Result<()> {
    let parent = path.parent().context("Missing journal parent")?;
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    crate::json_io::write(&mut temp, value)?;
    temp.as_file().sync_all()?;
    temp.persist(path).map_err(|e| e.error)?;
    Ok(())
}
pub fn try_lock(dir: &Path) -> Result<File> {
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(dir.join("lock"))?;
    file.try_lock()
        .context("Workspace is being changed by another agent; wait for it to finish")?;
    Ok(file)
}
async fn lock(dir: &Path) -> Result<File> {
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .mode(0o600)
        .open(dir.join("lock"))?;
    loop {
        match file.try_lock() {
            Ok(()) => return Ok(file),
            Err(std::fs::TryLockError::WouldBlock) => {
                tokio::time::sleep(std::time::Duration::from_millis(20)).await
            }
            Err(e) => return Err(e.into()),
        }
    }
}
pub fn safe_path(root: &Path, relative: &Path) -> Result<PathBuf> {
    if relative.as_os_str().is_empty()
        || relative
            .components()
            .any(|c| !matches!(c, Component::Normal(_)))
    {
        bail!("Invalid workspace path");
    }
    let mut parent = root.to_path_buf();
    let parts = relative.components().collect::<Vec<_>>();
    for part in &parts[..parts.len() - 1] {
        parent.push(part);
        match std::fs::symlink_metadata(&parent) {
            Ok(m) if m.file_type().is_symlink() || !m.is_dir() => bail!(
                "Workspace parent is not a real directory: {}",
                parent.display()
            ),
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
    }
    Ok(root.join(relative))
}
pub fn put_blob(dir: &Path, content: &[u8]) -> Result<String> {
    let hash = format!("{:x}", Sha256::digest(content));
    let path = dir.join("blobs").join(&hash);
    if !path.exists() {
        let mut temp = tempfile::NamedTempFile::new_in(dir.join("blobs"))?;
        temp.write_all(content)?;
        temp.as_file().sync_all()?;
        temp.persist(&path).map_err(|e| e.error)?;
    }
    Ok(hash)
}
fn verified_blob(dir: &Path, hash: &str) -> Result<PathBuf> {
    if hash.len() != 64 || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("Invalid blob hash");
    }
    let path = dir.join("blobs").join(hash);
    let mut input = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&path)?;
    let mut digest = Sha256::new();
    let mut buf = [0; 65536];
    loop {
        let n = input.read(&mut buf)?;
        if n == 0 {
            break;
        }
        digest.update(&buf[..n]);
    }
    if format!("{:x}", digest.finalize()) != hash {
        bail!("Workspace backup failed integrity verification");
    }
    Ok(path)
}
pub fn blob(dir: &Path, hash: &str) -> Result<Vec<u8>> {
    if hash.len() != 64 || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("Invalid blob hash");
    }
    let bytes = std::fs::read(dir.join("blobs").join(hash))?;
    if format!("{:x}", Sha256::digest(&bytes)) != hash {
        bail!("Workspace backup failed integrity verification");
    }
    Ok(bytes)
}
pub fn entry(path: &Path, dir: &Path, backup: bool) -> Result<Option<Entry>> {
    let meta = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    if meta.file_type().is_symlink() {
        return Ok(Some(Entry::Symlink {
            target: std::fs::read_link(path)?,
        }));
    }
    let mode = meta.permissions().mode() & 0o7777;
    if meta.is_dir() {
        return Ok(Some(Entry::Directory { mode }));
    }
    if !meta.is_file() {
        return Ok(Some(Entry::Special {
            file_type: meta.mode() & 0o170000,
        }));
    }
    if meta.nlink() > 1 {
        return Err(crate::blockers::Hardlink(path.into()).into());
    }
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)?;
    let mut digest = Sha256::new();
    let mut bytes = [0; 65536];
    loop {
        let n = file.read(&mut bytes)?;
        if n == 0 {
            break;
        }
        digest.update(&bytes[..n]);
    }
    let end = file.metadata()?;
    if meta.ino() != end.ino()
        || meta.len() != end.len()
        || meta.mtime() != end.mtime()
        || meta.mtime_nsec() != end.mtime_nsec()
        || meta.ctime() != end.ctime()
        || meta.ctime_nsec() != end.ctime_nsec()
    {
        bail!("File changed while checkpointing {}", path.display());
    }
    let hash = format!("{:x}", digest.finalize());
    if backup && !dir.join("blobs").join(&hash).exists() {
        file.rewind()?;
        let mut temp = tempfile::NamedTempFile::new_in(dir.join("blobs"))?;
        let mut copied = Sha256::new();
        loop {
            let n = file.read(&mut bytes)?;
            if n == 0 {
                break;
            }
            copied.update(&bytes[..n]);
            temp.write_all(&bytes[..n])?;
        }
        if format!("{:x}", copied.finalize()) != hash {
            bail!("File changed while saving backup: {}", path.display());
        }
        temp.as_file().sync_all()?;
        temp.persist(dir.join("blobs").join(&hash))
            .map_err(|e| e.error)?;
    }
    Ok(Some(Entry::File { hash, mode }))
}
fn file_snapshot(root: &Path, dir: &Path, files: &[PathBuf], backup: bool) -> Result<Tree> {
    let mut tree = Tree::new();
    for file in files {
        let relative = file.strip_prefix(root)?;
        let path = safe_path(root, relative)?;
        if let Some(value) = entry(&path, dir, backup)? {
            tree.insert(relative.to_path_buf(), value);
        }
    }
    Ok(tree)
}
fn diff(before: &Tree, after: &Tree) -> Plan {
    let mut plan = Plan::default();
    for path in before.keys().chain(after.keys()).collect::<BTreeSet<_>>() {
        if before.get(path) != after.get(path) {
            plan.before.insert(path.clone(), before.get(path).cloned());
            plan.after.insert(path.clone(), after.get(path).cloned());
        }
    }
    plan
}
pub struct Guard {
    root: PathBuf,
    dir: PathBuf,
    pending: Pending,
    _lock: File,
    finished: bool,
}
impl Guard {
    /// File tools have a known mutation set. Capture only those files; unrelated caches,
    /// build products and hardlinks cannot block a normal edit.
    pub async fn begin_file(root: &Path, owner: &str, file: PathBuf) -> Result<Self> {
        let dir = journal(root)?;
        let lock = lock(&dir).await?;
        if dir.join("pending.json").exists() || dir.join("transaction.json").exists() {
            bail!(
                "A workspace action was interrupted before its after-image was saved. Inspect the private journal before continuing; no new mutation was started."
            );
        }
        let files = vec![file];
        let before = file_snapshot(root, &dir, &files, true)?;
        let pending = Pending {
            owners: vec![owner.to_owned()],
            before,
            files,
        };
        save(&dir.join("pending.json"), &pending)?;
        Ok(Self {
            root: root.into(),
            dir,
            pending,
            _lock: lock,
            finished: false,
        })
    }
    pub fn finish(&mut self) -> Result<()> {
        if self.finished {
            return Ok(());
        }
        let after = file_snapshot(&self.root, &self.dir, &self.pending.files, false)?;
        let plan = diff(&self.pending.before, &after);
        if !plan.before.is_empty() {
            let record = Record {
                owners: self.pending.owners.clone(),
                plan,
                reverted: false,
            };
            let seq = std::fs::read_to_string(self.dir.join("sequence"))
                .ok()
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(0)
                + 1;
            save(
                &self.dir.join("records").join(format!("{seq:020}.json")),
                &record,
            )?;
            std::fs::write(self.dir.join("sequence"), seq.to_string())?;
        }
        std::fs::remove_file(self.dir.join("pending.json"))?;
        self.finished = true;
        Ok(())
    }
}
impl Drop for Guard {
    fn drop(&mut self) {
        if !self.finished {
            let _ = self.finish();
        }
    }
}

pub fn validate(root: &Path, dir: &Path, expected: &Changes, target: &Changes) -> Result<()> {
    for (relative, wanted) in expected {
        if matches!(wanted, Some(Entry::Special { .. }))
            || matches!(target.get(relative), Some(Some(Entry::Special { .. })))
        {
            bail!(
                "Cannot restore IPC/device state at {}; inspect this action manually",
                relative.display()
            );
        }
        let path = safe_path(root, relative)?;
        if entry(&path, dir, false)? != *wanted {
            bail!(
                "Refusing operation: {} changed outside this checkpoint/proposal",
                relative.display()
            );
        }
        // Deleting/replacing a directory must not remove newly added external children.
        if matches!(wanted, Some(Entry::Directory { .. }))
            && !matches!(target.get(relative), Some(Some(Entry::Directory { .. })))
        {
            let mut stack = vec![path];
            while let Some(path) = stack.pop() {
                for child in std::fs::read_dir(path)? {
                    let child = child?;
                    let path = child.path();
                    let rel = path.strip_prefix(root)?;
                    if !expected.contains_key(rel) {
                        bail!("Refusing to remove externally added path {}", rel.display());
                    }
                    if child.file_type()?.is_dir() {
                        stack.push(path);
                    }
                }
            }
        }
    }
    for entry in target.values().flatten() {
        if let Entry::File { hash, .. } = entry {
            verified_blob(dir, hash)?;
        }
    }
    Ok(())
}
fn install(root: &Path, dir: &Path, target: &Changes) -> Result<()> {
    // Remove leaves first, then create parents before children. Never recursively delete.
    let mut paths = target.keys().collect::<Vec<_>>();
    paths.sort_by_key(|p| std::cmp::Reverse(p.components().count()));
    for relative in &paths {
        let path = safe_path(root, relative)?;
        let old = std::fs::symlink_metadata(&path).ok();
        let wanted = &target[*relative];
        let keep_dir = old.as_ref().is_some_and(|m| m.is_dir())
            && matches!(wanted, Some(Entry::Directory { .. }));
        if keep_dir {
            continue;
        }
        if let Some(meta) = old {
            if meta.is_dir() {
                std::fs::remove_dir(&path)?;
            } else if wanted.is_none() || matches!(wanted, Some(Entry::Directory { .. })) {
                std::fs::remove_file(&path)?;
            }
        }
    }
    paths.reverse();
    for relative in paths {
        let path = safe_path(root, relative)?;
        match &target[relative] {
            None => {}
            Some(Entry::Special { .. }) => bail!("Cannot install IPC/device state"),
            Some(Entry::Directory { .. }) => {
                if !path.exists() {
                    std::fs::create_dir(&path)?;
                }
            }
            Some(Entry::File { hash, mode }) => {
                let backup = verified_blob(dir, hash)?;
                let mut temp =
                    tempfile::NamedTempFile::new_in(path.parent().context("Missing parent")?)?;
                std::io::copy(&mut File::open(backup)?, &mut temp)?;
                temp.as_file()
                    .set_permissions(std::fs::Permissions::from_mode(*mode))?;
                temp.as_file().sync_all()?;
                temp.persist(&path).map_err(|e| e.error)?;
            }
            Some(Entry::Symlink { target }) => {
                let temp = path.with_file_name(crate::protocol::id(".texo-link"));
                std::os::unix::fs::symlink(target, &temp)?;
                if let Err(e) = std::fs::rename(&temp, &path) {
                    let _ = std::fs::remove_file(temp);
                    return Err(e.into());
                }
            }
        }
    }
    // Directory permissions come last, so restoring a read-only parent still works.
    for (relative, value) in target.iter().rev() {
        if let Some(Entry::Directory { mode }) = value {
            std::fs::set_permissions(root.join(relative), std::fs::Permissions::from_mode(*mode))?;
        }
    }
    Ok(())
}
pub fn apply(root: &Path, dir: &Path, plan: &Plan) -> Result<usize> {
    validate(root, dir, &plan.before, &plan.after)?;
    // Back up current affected files so an I/O failure can roll back our partial transaction.
    for relative in plan.before.keys() {
        entry(&safe_path(root, relative)?, dir, true)?;
    }
    save(&dir.join("transaction.json"), plan)?;
    if let Err(error) = install(root, dir, &plan.after) {
        if let Err(rollback) = install(root, dir, &plan.before) {
            bail!(
                "Operation failed: {error}; rollback failed: {rollback}. Recovery is saved in {}",
                dir.join("transaction.json").display()
            );
        }
        std::fs::remove_file(dir.join("transaction.json"))?;
        return Err(error);
    }
    std::fs::remove_file(dir.join("transaction.json"))?;
    Ok(plan.after.len())
}
pub fn rewind(root: &Path, owner: &str) -> Result<usize> {
    let dir = journal(root)?;
    let _lock = try_lock(&dir)?;
    if dir.join("pending.json").exists() || dir.join("transaction.json").exists() {
        bail!("An incomplete workspace transaction needs inspection before rewind");
    }
    let mut records =
        std::fs::read_dir(dir.join("records"))?.collect::<std::io::Result<Vec<_>>>()?;
    records.sort_by_key(|e| e.file_name());
    let mut merged = Plan::default();
    let mut selected = vec![];
    for file in records {
        let record: Record = serde_json::from_slice(&std::fs::read(file.path())?)?;
        if record.reverted || !record.owners.iter().any(|s| s == owner) {
            continue;
        }
        for (path, before) in &record.plan.before {
            if let Some(previous) = merged.after.get(path)
                && previous != before
            {
                bail!(
                    "External or other-session changes overlap this checkpoint: {}",
                    path.display()
                );
            }
            merged.before.entry(path.clone()).or_insert(before.clone());
            merged
                .after
                .insert(path.clone(), record.plan.after[path].clone());
        }
        selected.push((file.path(), record));
    }
    let count = apply(
        root,
        &dir,
        &Plan {
            before: merged.after,
            after: merged.before,
        },
    )?;
    for (path, mut record) in selected {
        record.reverted = true;
        save(&path, &record)?;
    }
    Ok(count)
}

pub fn summary(root: &Path, owner: &str) -> Result<serde_json::Value> {
    let dir = journal(root)?;
    let mut actions = 0;
    let mut paths = BTreeSet::new();
    for file in std::fs::read_dir(dir.join("records"))? {
        let record: Record = serde_json::from_slice(&std::fs::read(file?.path())?)?;
        if !record.reverted && record.owners.iter().any(|s| s == owner) {
            actions += 1;
            paths.extend(record.plan.after.keys().cloned());
        }
    }
    Ok(serde_json::json!({"id":owner,"actions":actions,"paths":paths}))
}
