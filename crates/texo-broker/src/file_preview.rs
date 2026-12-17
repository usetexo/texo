//! A file session grants a canonical root, never a client-supplied arbitrary root.
//! Capability IDs are private main-owned random UUIDs. No shell, network, writes,
//! exported raw handles, or persistence. Reads retain descriptors and metadata.
use anyhow::{Context, Result, bail, ensure};
use base64::Engine;
use texo_proto::{Session, SessionKind};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    fs::{File, Metadata},
    io::{Read, Seek, SeekFrom},
    os::unix::fs::MetadataExt,
    path::{Component, Path, PathBuf},
    time::{Duration, Instant},
};
const MAX_LEASES: usize = 32;
const MAX_HANDLES: usize = 16;
const MAX_ENTRIES: usize = 2000;
const MAX_RESOURCES: usize = 2000;
const MAX_CHUNK: u32 = texo_proto::broker::MAX_FILE_CHUNK;
const BYTE_BUDGET: u64 = 2 * 1024 * 1024 * 1024;
const IDLE: Duration = Duration::from_secs(5 * 60);

#[derive(Debug, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Command {
    Open {
        id: String,
        session: String,
        expected_created: u64,
        expected_path: PathBuf,
        #[serde(default)]
        document: Option<PathBuf>,
    },
    List {
        id: String,
        session: String,
        path: PathBuf,
    },
    Read {
        id: String,
        session: String,
        path: PathBuf,
        offset: u64,
        len: u32,
        #[serde(default)]
        version: Option<String>,
    },
    Close {
        id: String,
        session: String,
    },
}
impl Command {
    pub fn session(&self) -> &str {
        match self {
            Self::Open { session, .. }
            | Self::List { session, .. }
            | Self::Read { session, .. }
            | Self::Close { session, .. } => session,
        }
    }
    pub fn id(&self) -> &str {
        match self {
            Self::Open { id, .. }
            | Self::List { id, .. }
            | Self::Read { id, .. }
            | Self::Close { id, .. } => id,
        }
    }
}
struct Resource {
    file: File,
    path: PathBuf,
    version: String,
    touched: Instant,
}
struct Lease {
    session: String,
    incarnation: u64,
    source: PathBuf,
    root: PathBuf,
    root_id: (u64, u64),
    directory: File,
    authority_directory: File,
    authority_root: PathBuf,
    primary: Option<PathBuf>,
    touched: Instant,
    resources: HashMap<PathBuf, Resource>,
    versions: HashMap<PathBuf, String>,
    bytes: u64,
}
#[derive(Default)]
pub struct Leases {
    active: HashMap<String, Lease>,
    revoked: HashMap<String, Instant>,
}
fn version(meta: &Metadata) -> String {
    let text = format!(
        "{}:{}:{}:{}:{}:{}:{}:{}",
        meta.dev(),
        meta.ino(),
        meta.len(),
        meta.mtime(),
        meta.mtime_nsec(),
        meta.ctime(),
        meta.ctime_nsec(),
        meta.mode()
    );
    format!("{:x}", Sha256::digest(text.as_bytes()))
}
fn source(session: Option<&Session>) -> Result<(String, u64, PathBuf)> {
    let session = session.context("File session not found; the original source is no longer valid")?;
    ensure!(!session.archived, "File session archived; the original source is no longer valid");
    let SessionKind::File { path } = &session.kind else {
        bail!("Source is not a file session")
    };
    ensure!(path.is_absolute(), "File session root must be an absolute path");
    Ok((
        session.id.as_str().to_owned(),
        session.created_at,
        path.clone(),
    ))
}
fn bounded(path: &Path, root: &Path) -> Result<PathBuf> {
    ensure!(
        path.is_absolute() && !path.as_os_str().is_empty(),
        "Path must be absolute"
    );
    let target = path.canonicalize().context("File path is not readable")?;
    ensure!(target.starts_with(root), "Resource is outside the source session root");
    Ok(target)
}
fn read_target(path: &Path, lease: &Lease) -> Result<PathBuf> {
    ensure!(path.is_absolute(), "Resource path must be absolute");
    let target = path.canonicalize().context("File path is not readable")?;
    ensure!(
        target.starts_with(&lease.root) || lease.primary.as_ref() == Some(&target),
        "Resource is outside the preview directory"
    );
    Ok(target)
}
fn root_unchanged(lease: &Lease) -> Result<()> {
    let root = lease.root.canonicalize().context("Source root is no longer readable")?;
    ensure!(
        root.starts_with(&lease.authority_root),
        "Preview root is outside the source session"
    );
    let meta = std::fs::metadata(&root)?;
    ensure!(
        root == lease.root && (meta.dev(), meta.ino()) == lease.root_id,
        "Source root changed; reopen the preview"
    );
    Ok(())
}
// Open every canonical component relative to a held directory, with no symlink
// following at any level. A canonicalize + final O_NOFOLLOW alone is insufficient:
// an intermediate directory can be replaced between those two operations.
fn open_beneath(directory: &File, relative: &Path, is_dir: bool) -> Result<File> {
    ensure!(!relative.is_absolute(), "Resource must be relative to an authorized descriptor");
    let mut current = directory.try_clone()?;
    let components: Vec<_> = relative.components().collect();
    for (index, component) in components.iter().enumerate() {
        let Component::Normal(name) = component else {
            bail!("Invalid resource path component")
        };
        let last = index + 1 == components.len();
        let mut flags = rustix::fs::OFlags::RDONLY
            | rustix::fs::OFlags::NOFOLLOW
            | rustix::fs::OFlags::CLOEXEC
            | rustix::fs::OFlags::NONBLOCK
            | rustix::fs::OFlags::NOCTTY;
        if !last || is_dir {
            flags |= rustix::fs::OFlags::DIRECTORY;
        }
        current = File::from(rustix::fs::openat(
            &current,
            *name,
            flags,
            rustix::fs::Mode::empty(),
        )?);
    }
    Ok(current)
}
fn open_absolute_directory(path: &Path) -> Result<File> {
    ensure!(path.is_absolute(), "Source root must be an absolute path");
    let slash = File::open("/")?;
    open_beneath(&slash, path.strip_prefix("/")?, true)
}
fn open_target(target: &Path, lease: &Lease, is_dir: bool) -> Result<File> {
    if let Ok(relative) = target.strip_prefix(&lease.root) {
        open_beneath(&lease.directory, relative, is_dir)
    } else {
        ensure!(lease.primary.as_deref() == Some(target), "Resource does not belong to the original preview");
        open_beneath(
            &lease.authority_directory,
            target.strip_prefix(&lease.authority_root)?,
            is_dir,
        )
    }
}
fn open_resource(path: &Path, lease: &Lease) -> Result<Resource> {
    root_unchanged(lease)?;
    let target = read_target(path, lease)?;
    ensure!(std::fs::metadata(&target)?.is_file(), "Only regular files are allowed");
    let file = open_target(&target, lease, false)?;
    let meta = file.metadata()?;
    ensure!(meta.is_file(), "Only regular files are allowed");
    let after = std::fs::metadata(&target)?;
    ensure!(
        version(&meta) == version(&after) && read_target(path, lease)? == target,
        "File source changed while opening"
    );
    root_unchanged(lease)?;
    Ok(Resource {
        file,
        path: target,
        version: version(&meta),
        touched: Instant::now(),
    })
}
// Used after blocking IO too: no bytes are delivered if the source session was
// retired/replaced while the read was running. No workspace lock spans disk IO.
pub fn same_source(before: Option<&Session>, after: Option<&Session>) -> bool {
    match (source(before), source(after)) {
        (Ok(before), Ok(after)) => before == after,
        _ => false,
    }
}
impl Leases {
    pub fn retire_all(&mut self) { self.active.clear(); self.revoked.clear(); }
    pub fn retire(&mut self, id: &str) {
        self.active.remove(id);
    }
    pub fn reap(&mut self) {
        self.active
            .retain(|_, lease| lease.touched.elapsed() < IDLE);
        self.revoked.retain(|_, at| at.elapsed() < IDLE * 2);
    }
    pub fn call(&mut self, command: Command, session: Option<&Session>) -> Result<Value> {
        self.reap();
        let id = command.id().to_owned();
        ensure!(
            id.len() == 36
                && id
                    .bytes()
                    .enumerate()
                    .all(|(i, b)| if [8, 13, 18, 23].contains(&i) {
                        b == b'-'
                    } else {
                        b.is_ascii_hexdigit()
                    }),
            "Invalid preview lease ID"
        );
        if matches!(command, Command::Close { .. }) {
            if let Some(lease) = self.active.get(&id) {
                ensure!(lease.session == command.session(), "Preview source mismatch");
            }
            self.active.remove(&id);
            if self.revoked.len() >= 1024 {
                if let Some(old) = self
                    .revoked
                    .iter()
                    .min_by_key(|(_, at)| **at)
                    .map(|(id, _)| id.clone())
                {
                    self.revoked.remove(&old);
                }
            }
            self.revoked.insert(id, Instant::now());
            return Ok(json!({"kind":"closed"}));
        }
        let (session_id, created, source) = source(session)?;
        ensure!(session_id == command.session(), "File session identity mismatch");
        if let Command::Open {
            expected_created,
            expected_path,
            ..
        } = &command
        {
            ensure!(
                *expected_created == created && expected_path == &source,
                "File session was replaced or its root changed"
            );
            ensure!(
                !self.revoked.contains_key(&id),
                "Preview lease revoked; rejecting late open"
            );
            ensure!(!self.active.contains_key(&id), "Lease ID already used; reopen the preview");
            ensure!(
                self.active.len() < MAX_LEASES,
                "Too many open file sources; close some previews"
            );
            let mut target = source.canonicalize().context("File session root is not readable")?;
            let source_meta = std::fs::metadata(&target)?;
            ensure!(
                source_meta.is_file() || source_meta.is_dir(),
                "Source is not a regular file or directory"
            );
            let authority_root = if source_meta.is_dir() {
                target.clone()
            } else {
                source.parent().context("Missing file parent directory")?.canonicalize()?
            };
            ensure!(
                target.starts_with(&authority_root),
                "Source symlink points outside the original session parent directory"
            );
            let mut root = authority_root.clone();
            let mut primary = None;
            if let Command::Open {
                document: Some(document),
                ..
            } = &command
            {
                target = bounded(document, &authority_root)?;
                root = bounded(
                    document.parent().context("Missing preview parent directory")?,
                    &authority_root,
                )?;
                ensure!(root.is_dir(), "Preview root is not a directory");
                primary = Some(target.clone());
            }
            let info = std::fs::metadata(&target)?;
            let authority_directory = open_absolute_directory(&authority_root)?;
            let directory = open_beneath(
                &authority_directory,
                root.strip_prefix(&authority_root)?,
                true,
            )?;
            let root_meta = directory.metadata()?;
            ensure!(
                version(&root_meta) == version(&std::fs::metadata(&root)?),
                "Source root changed while opening"
            );
            let reply = json!({"kind":"opened","path":target,"root":root,"directory":info.is_dir(),"version":version(&info)});
            self.active.insert(
                id,
                Lease {
                    session: session_id,
                    incarnation: created,
                    source,
                    root,
                    root_id: (root_meta.dev(), root_meta.ino()),
                    directory,
                    authority_directory,
                    authority_root,
                    primary,
                    touched: Instant::now(),
                    resources: HashMap::new(),
                    versions: HashMap::new(),
                    bytes: 0,
                },
            );
            return Ok(reply);
        }
        let lease = self
            .active
            .get_mut(&id)
            .context("Remote preview lease expired or connection changed; reopen the preview")?;
        ensure!(
            lease.session == session_id && lease.incarnation == created && lease.source == source,
            "File session source changed"
        );
        root_unchanged(lease)?;
        lease.touched = Instant::now();
        match command {
            Command::List { path, .. } => {
                let target = bounded(&path, &lease.root)?;
                ensure!(target.is_dir(), "Path is not a directory");
                let directory = open_target(&target, lease, true)?;
                let directory_id = version(&directory.metadata()?);
                ensure!(
                    directory_id == version(&std::fs::metadata(&target)?),
                    "Directory changed while opening"
                );
                let mut iterator = rustix::fs::Dir::read_from(&directory)?;
                let mut entries = Vec::new();
                let mut truncated = false;
                while let Some(item) = iterator.read() {
                    let item = item?;
                    let name = item
                        .file_name()
                        .to_str()
                        .context("Directory contains unencodable filenames; refusing to return an incomplete listing")?
                        .to_owned();
                    if name == "." || name == ".." {
                        continue;
                    }
                    if entries.len() >= MAX_ENTRIES {
                        truncated = true;
                        break;
                    }
                    let path = target.join(&name);
                    let link = std::fs::symlink_metadata(&path)
                        .map(|m| m.file_type().is_symlink())
                        .unwrap_or(false);
                    let safe = bounded(&path, &lease.root).ok();
                    let meta = safe.as_ref().and_then(|p| {
                        let kind = std::fs::metadata(p).ok()?;
                        if !kind.is_file() && !kind.is_dir() {
                            return None;
                        }
                        let file = open_target(p, lease, kind.is_dir()).ok()?;
                        let meta = file.metadata().ok()?;
                        (bounded(&path, &lease.root).ok().as_ref() == Some(p)
                            && version(&meta) == version(&std::fs::metadata(p).ok()?))
                        .then_some(meta)
                    });
                    entries.push(json!({"name":name,"dir":meta.as_ref().is_some_and(|m|m.is_dir()),"size":meta.as_ref().map(|m|m.len()).unwrap_or(0),"modified":meta.as_ref().map(|m|m.mtime()).unwrap_or(0),"link":link,"readable":meta.is_some()}));
                }
                entries.sort_by_key(|e| {
                    (
                        !e["dir"].as_bool().unwrap_or(false),
                        e["name"].as_str().unwrap_or("").to_lowercase(),
                        e["name"].as_str().unwrap_or("").to_owned(),
                    )
                });
                ensure!(
                    bounded(&path, &lease.root)? == target
                        && directory_id == version(&std::fs::metadata(&target)?)
                        && directory_id == version(&directory.metadata()?),
                    "Directory source changed"
                );
                root_unchanged(lease)?;
                let parent = target.parent().filter(|p| p.starts_with(&lease.root));
                Ok(
                    json!({"kind":"directory","path":target,"parent":parent,"entries":entries,"truncated":truncated}),
                )
            }
            Command::Read {
                path,
                offset,
                len,
                version: expected,
                ..
            } => {
                ensure!(len > 0 && len <= MAX_CHUNK, "Read length exceeds the 256 KiB limit");
                let target = read_target(&path, lease)?;
                if !lease.resources.contains_key(&target) {
                    ensure!(
                        lease.versions.contains_key(&target)
                            || lease.versions.len() < MAX_RESOURCES,
                        "Preview exceeds 2000 resources; reopen the preview"
                    );
                    let resource = open_resource(&path, lease)?;
                    if let Some(original) = lease.versions.get(&target) {
                        ensure!(*original == resource.version, "File changed; refresh the preview");
                    }
                    if lease.resources.len() >= MAX_HANDLES {
                        let oldest = lease
                            .resources
                            .iter()
                            .min_by_key(|(_, resource)| resource.touched)
                            .map(|(path, _)| path.clone())
                            .unwrap();
                        lease.resources.remove(&oldest);
                    }
                    lease
                        .versions
                        .insert(target.clone(), resource.version.clone());
                    lease.resources.insert(target.clone(), resource);
                }
                let resource = lease.resources.get_mut(&target).unwrap();
                resource.touched = Instant::now();
                ensure!(
                    resource.path == target && path.canonicalize()? == target,
                    "Resource source changed"
                );
                let meta = resource.file.metadata()?;
                ensure!(
                    version(&meta) == resource.version
                        && version(&std::fs::metadata(&target)?) == resource.version,
                    "File changed; refresh the preview"
                );
                if let Some(expected) = expected {
                    ensure!(expected == resource.version, "File version does not match the original preview");
                }
                ensure!(offset <= meta.len(), "Read offset exceeds end of file");
                let length = (u64::from(len)).min(meta.len() - offset) as usize;
                ensure!(
                    lease.bytes.saturating_add(length as u64) <= BYTE_BUDGET,
                    "Preview read limit of 2 GiB reached; reopen the preview"
                );
                let mut data = vec![0u8; length];
                resource.file.seek(SeekFrom::Start(offset))?;
                resource.file.read_exact(&mut data)?;
                ensure!(
                    version(&resource.file.metadata()?) == resource.version
                        && version(&std::fs::metadata(&target)?) == resource.version,
                    "File changed during reading"
                );
                let file_version = resource.version.clone();
                root_unchanged(lease)?;
                lease.bytes += length as u64;
                Ok(
                    json!({"kind":"bytes","path":target,"offset":offset,"size":meta.len(),"version":file_version,"modifiedMs":meta.mtime()*1000+meta.mtime_nsec()/1_000_000,"changedMs":meta.ctime()*1000+meta.ctime_nsec()/1_000_000,"accessedMs":meta.atime()*1000+meta.atime_nsec()/1_000_000,"data":base64::engine::general_purpose::STANDARD.encode(data)}),
                )
            }
            _ => unreachable!(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use texo_proto::{Liveness, SessionId, SessionState};
    fn session(path: &Path) -> Session {
        Session {
            creation: None,
            id: SessionId::from_raw("private-file"),
            kind: SessionKind::File { path: path.into() },
            title: "private".into(),
            archived: false,
            foreground: None,
            shell_commands: Vec::new(),
            program_records: vec![],
            terminal_reports: false,
            renamed: false,
            content_title: None,
            task: None,
            state: SessionState::Idle,
            liveness: Liveness::Restorable,
            created_at: 1,
            snapshot: None,
            parent: None,
            agent: None,
            host_build: None,
            touched: Vec::new(),
            touched_thread: None,
            touched_after: None,
            handoff: None,
            progress: None,
        }
    }
    fn call(book: &mut Leases, s: &Session, action: Value) -> Result<Value> {
        let mut value = action;
        value["id"] = json!("11111111-1111-4111-8111-111111111111");
        value["session"] = json!(s.id.as_str());
        if value["action"] == "open" {
            value["expected_created"] = json!(s.created_at);
            if let SessionKind::File { path } = &s.kind {
                value["expected_path"] = json!(path);
            }
        }
        book.call(serde_json::from_value(value)?, Some(s))
    }
    #[test]
    fn real_file_listing_ranges_revoke_and_changed_incarnation() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::write(root.join("hello.txt"), b"abcdef").unwrap();
        std::fs::create_dir(root.join("nested")).unwrap();
        let mut s = session(&root);
        let mut book = Leases::default();
        call(&mut book, &s, json!({"action":"open"})).unwrap();
        let listing = call(&mut book, &s, json!({"action":"list","path":root})).unwrap();
        assert_eq!(listing["entries"].as_array().unwrap().len(), 2);
        let bytes = call(
            &mut book,
            &s,
            json!({"action":"read","path":root.join("hello.txt"),"offset":2,"len":3}),
        )
        .unwrap();
        assert_eq!(bytes["data"], "Y2Rl");
        s.created_at = 2;
        assert!(
            call(
                &mut book,
                &s,
                json!({"action":"read","path":root.join("hello.txt"),"offset":0,"len":1})
            )
            .is_err()
        );
        call(&mut book, &s, json!({"action":"close"})).unwrap();
        assert!(book.active.is_empty());
        assert!(call(&mut book, &s, json!({"action":"list","path":root})).is_err());
    }
    #[test]
    fn symlink_and_document_resource_roots_use_actual_filesystem_boundaries() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let docs = root.join("docs");
        std::fs::create_dir(&docs).unwrap();
        std::fs::write(docs.join("index.html"), b"private").unwrap();
        std::fs::write(root.join("secret.txt"), b"outside-document-root").unwrap();
        std::os::unix::fs::symlink(root.join("secret.txt"), docs.join("escape.txt")).unwrap();
        let s = session(&root);
        let mut book = Leases::default();
        call(
            &mut book,
            &s,
            json!({"action":"open","document":docs.join("index.html")}),
        )
        .unwrap();
        assert!(
            call(
                &mut book,
                &s,
                json!({"action":"read","path":docs.join("escape.txt"),"offset":0,"len":1})
            )
            .is_err()
        );
        assert!(
            call(
                &mut book,
                &s,
                json!({"action":"read","path":root.join("secret.txt"),"offset":0,"len":1})
            )
            .is_err()
        );
        assert!(call(&mut book, &s, json!({"action":"list","path":root})).is_err());
        assert!(
            call(
                &mut book,
                &s,
                json!({"action":"read","path":docs.join("index.html"),"offset":0,"len":MAX_CHUNK+1})
            )
            .is_err()
        );
    }
    #[test]
    fn same_size_mutation_and_replacement_cannot_change_a_pinned_resource() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let path = root.join("text");
        std::fs::write(&path, b"aaaa").unwrap();
        let s = session(&root);
        let mut book = Leases::default();
        call(&mut book, &s, json!({"action":"open"})).unwrap();
        let first = call(
            &mut book,
            &s,
            json!({"action":"read","path":path,"offset":0,"len":2}),
        )
        .unwrap();
        std::fs::write(&path, b"bbbb").unwrap();
        assert!(
            call(
                &mut book,
                &s,
                json!({"action":"read","path":path,"offset":2,"len":2,"version":first["version"]})
            )
            .is_err()
        );
        std::fs::rename(&path, root.join("old")).unwrap();
        std::fs::write(&path, b"cccc").unwrap();
        assert!(
            call(
                &mut book,
                &s,
                json!({"action":"read","path":path,"offset":0,"len":1})
            )
            .is_err()
        );
    }
    #[test]
    fn close_before_late_open_is_a_tombstone_and_idle_leases_drop_descriptors() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let s = session(&root);
        let mut book = Leases::default();
        call(&mut book, &s, json!({"action":"close"})).unwrap();
        assert!(call(&mut book, &s, json!({"action":"open"})).is_err());
        book.revoked.clear();
        call(&mut book, &s, json!({"action":"open"})).unwrap();
        book.active.values_mut().next().unwrap().touched =
            Instant::now() - IDLE - Duration::from_secs(1);
        book.reap();
        assert!(book.active.is_empty());
    }
    #[test]
    fn initial_open_requires_the_original_creation_and_path_receipt() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let s = session(&root);
        let mut book = Leases::default();
        let wrong:Command=serde_json::from_value(json!({"action":"open","id":"22222222-2222-4222-8222-222222222222","session":s.id.as_str(),"expected_created":2,"expected_path":root})).unwrap();
        assert!(book.call(wrong, Some(&s)).is_err());
        assert!(book.active.is_empty());
    }
    #[test]
    fn nonfile_source_unknown_fields_duplicate_id_and_archive_are_rejected() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let mut s = session(&root);
        let mut book = Leases::default();
        call(&mut book, &s, json!({"action":"open"})).unwrap();
        assert!(call(&mut book, &s, json!({"action":"open"})).is_err());
        assert!(
            call(
                &mut book,
                &s,
                json!({"action":"list","path":root,"root":"/"})
            )
            .is_err()
        );
        s.archived = true;
        assert!(call(&mut book, &s, json!({"action":"list","path":root})).is_err());
        assert_eq!(book.active.len(), 1);
        call(&mut book, &s, json!({"action":"close"})).unwrap();
        assert!(book.active.is_empty());
    }
    #[test]
    fn nofollow_covers_intermediate_components_and_root_replacement() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let source = root.join("source");
        let outside = root.join("outside");
        std::fs::create_dir_all(source.join("nested")).unwrap();
        std::fs::create_dir(&outside).unwrap();
        std::fs::write(source.join("nested/file"), b"allowed").unwrap();
        std::fs::write(outside.join("file"), b"SECRET").unwrap();
        let directory = open_absolute_directory(&source).unwrap();
        // Exact worst-case interleaving: path authorization happened, then an
        // ancestor is exchanged for a symlink before the descriptor open.
        std::fs::rename(source.join("nested"), source.join("held")).unwrap();
        std::os::unix::fs::symlink(&outside, source.join("nested")).unwrap();
        assert!(open_beneath(&directory, Path::new("nested/file"), false).is_err());
        let s = session(&source);
        let mut book = Leases::default();
        call(&mut book, &s, json!({"action":"open"})).unwrap();
        std::fs::rename(&source, root.join("old-root")).unwrap();
        std::fs::create_dir(&source).unwrap();
        std::fs::write(source.join("file"), b"NEW").unwrap();
        assert!(
            call(
                &mut book,
                &s,
                json!({"action":"read","path":source.join("file"),"offset":0,"len":3})
            )
            .is_err()
        );
    }
    #[test]
    fn descriptor_eviction_retains_versions_and_resources_remain_bounded() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let s = session(&root);
        let mut book = Leases::default();
        for index in 0..=MAX_HANDLES {
            std::fs::write(root.join(index.to_string()), b"one").unwrap();
        }
        call(&mut book, &s, json!({"action":"open"})).unwrap();
        for index in 0..=MAX_HANDLES {
            call(
                &mut book,
                &s,
                json!({"action":"read","path":root.join(index.to_string()),"offset":0,"len":3}),
            )
            .unwrap();
        }
        assert_eq!(
            book.active.values().next().unwrap().resources.len(),
            MAX_HANDLES
        );
        std::fs::write(root.join("0"), b"two").unwrap();
        assert!(
            call(
                &mut book,
                &s,
                json!({"action":"read","path":root.join("0"),"offset":0,"len":3})
            )
            .is_err()
        );
        let lease = book.active.values_mut().next().unwrap();
        lease.bytes = BYTE_BUDGET;
        assert!(
            call(
                &mut book,
                &s,
                json!({"action":"read","path":root.join("1"),"offset":0,"len":1})
            )
            .is_err()
        );
    }
    #[test]
    fn source_comparison_rejects_archive_missing_kind_root_and_creation_changes() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let original = session(&root);
        assert!(same_source(Some(&original), Some(&original)));
        assert!(!same_source(Some(&original), None));
        let mut changed = original.clone();
        changed.archived = true;
        assert!(!same_source(Some(&original), Some(&changed)));
        changed = original.clone();
        changed.created_at += 1;
        assert!(!same_source(Some(&original), Some(&changed)));
        changed = original.clone();
        changed.kind = SessionKind::File {
            path: root.join("other"),
        };
        assert!(!same_source(Some(&original), Some(&changed)));
        changed.kind = serde_json::from_value(json!({"kind":"web","url":"about:blank"})).unwrap();
        assert!(!same_source(Some(&original), Some(&changed)));
        assert!(call(&mut Leases::default(), &changed, json!({"action":"open"})).is_err());
    }
    #[test]
    fn a_file_session_symlink_never_grants_its_outside_target_parent() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let source = root.join("source");
        let outside = root.join("outside");
        std::fs::create_dir(&source).unwrap();
        std::fs::create_dir(&outside).unwrap();
        std::fs::write(outside.join("secret"), b"secret").unwrap();
        std::os::unix::fs::symlink(outside.join("secret"), source.join("alias.txt")).unwrap();
        let mut book = Leases::default();
        assert!(
            call(
                &mut book,
                &session(&source.join("alias.txt")),
                json!({"action":"open"})
            )
            .is_err()
        );
        assert!(book.active.is_empty());
        std::fs::create_dir(source.join("nested")).unwrap();
        std::fs::write(source.join("nested/original.txt"), b"allowed").unwrap();
        std::os::unix::fs::symlink(source.join("nested/original.txt"), source.join("named.txt"))
            .unwrap();
        let receipt = call(
            &mut book,
            &session(&source.join("named.txt")),
            json!({"action":"open"}),
        )
        .unwrap();
        assert_eq!(receipt["root"], json!(source));
    }
}
