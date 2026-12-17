//! Repository invalidation, not Git execution. Native events are coalesced, ignored
//! output is excluded, and every watch belongs to a live client connection.
use std::collections::{BTreeSet, HashMap, HashSet};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, RwLock};
use std::time::Duration;

use anyhow::{Context, Result, bail};
use texo_proto::broker::Event;
use ignore::gitignore::{Gitignore, GitignoreBuilder};
use notify::{EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use tokio::sync::{Notify, broadcast};

const MAX_ROOTS: usize = 128;
const MAX_DIRECTORIES: usize = 8192;
const MAX_ENTRIES: usize = 250_000;

#[cfg(target_os = "macos")]
mod parent;

struct Root {
    requested: PathBuf,
    path: PathBuf,
    directories: HashSet<PathBuf>,
    ignores: Vec<(PathBuf, Gitignore)>,
    metadata: Vec<PathBuf>,
    watches: Vec<(PathBuf, RecursiveMode)>,
    #[cfg(target_os = "macos")]
    identity: (u64, u64),
}

impl Root {
    fn load(requested: PathBuf) -> Result<Self> {
        let path = requested
            .canonicalize()
            .with_context(|| format!("{} is unavailable", requested.display()))?;
        #[cfg(target_os = "macos")]
        let identity = {
            let metadata = std::fs::metadata(&path)?;
            (metadata.dev(), metadata.ino())
        };
        let mut root = Self {
            requested,
            path,
            directories: HashSet::new(),
            ignores: vec![],
            metadata: vec![],
            watches: vec![],
            #[cfg(target_os = "macos")]
            identity,
        };
        // Respect Git ignores, but not search-only .ignore files: tracked hidden
        // source files must still update their change rows. Do not follow symlinks.
        let mut walk = ignore::WalkBuilder::new(&root.path);
        walk.hidden(false)
            .ignore(false)
            .parents(false)
            .git_global(false)
            .follow_links(false)
            .filter_entry(|e| e.file_name() != ".git");
        for (index, entry) in walk.build().enumerate() {
            if index >= MAX_ENTRIES {
                bail!("repository is too large for bounded watching");
            }
            let entry = entry?;
            if entry.file_type().is_some_and(|t| t.is_dir()) {
                if root.directories.len() >= MAX_DIRECTORIES {
                    bail!("too many repository directories");
                }
                let dir = entry.path().to_path_buf();
                let mut builder = GitignoreBuilder::new(&dir);
                let ignore = dir.join(".gitignore");
                if ignore.is_file() {
                    let _ = builder.add(ignore);
                }
                if dir == root.path {
                    let exclude = dir.join(".git/info/exclude");
                    if exclude.is_file() {
                        let _ = builder.add(exclude);
                    }
                }
                root.ignores.push((dir.clone(), builder.build()?));
                root.directories.insert(dir);
            }
        }
        root.ignores
            .sort_by_key(|(dir, _)| dir.components().count());
        let git = root.path.join(".git");
        let git = if git.is_file() {
            let text = std::fs::read_to_string(&git)?;
            let target = text
                .trim()
                .strip_prefix("gitdir:")
                .context("invalid .git file")?
                .trim();
            root.path.join(target).canonicalize()?
        } else {
            git
        };
        if git.is_dir() {
            if let Ok(common) = std::fs::read_to_string(git.join("commondir")) {
                root.metadata.push(git.join(common.trim()).canonicalize()?);
            }
            root.metadata.push(git);
        }
        // A worktree gitdir can live inside its common metadata directory.
        // Match the most specific directory first so its HEAD is not mistaken
        // for an irrelevant common-dir worktrees/ entry.
        root.metadata
            .sort_by_key(|path| std::cmp::Reverse(path.components().count()));
        root.watches = root.watch_paths()?;
        Ok(root)
    }

    fn interested(&self, path: &Path) -> bool {
        if path == self.path {
            return true;
        }
        for git in &self.metadata {
            if let Ok(relative) = path.strip_prefix(git) {
                // Object writes, reflogs and index.lock are not status changes.
                // Index/HEAD/ref atomic renames are; ignoring reads avoids loops.
                let first = relative.components().next().map(|c| c.as_os_str());
                return first.is_none()
                    || matches!(
                        first.and_then(|s| s.to_str()),
                        Some(
                            "HEAD"
                                | "index"
                                | "refs"
                                | "packed-refs"
                                | "config"
                                | "info"
                                | "commondir"
                        )
                    );
            }
        }
        if !path.starts_with(&self.path) {
            return false;
        }
        if path == self.path.join(".git") {
            return true;
        }
        if path.components().any(|c| c.as_os_str() == ".git") {
            return false;
        }
        let is_dir = self.directories.contains(path) || path.is_dir();
        // The parent membership excludes events from ignored descendants even
        // when the macOS stream recursively reports them.
        if !self.directories.contains(path)
            && !path.parent().is_some_and(|p| self.directories.contains(p))
        {
            return false;
        }
        if path.file_name().is_some_and(|s| s == ".gitignore") {
            return true;
        }
        for (base, matcher) in self.ignores.iter().rev() {
            if path.starts_with(base) {
                let found = matcher.matched_path_or_any_parents(path, is_dir);
                if found.is_ignore() {
                    return false;
                }
                if found.is_whitelist() {
                    break;
                }
            }
        }
        true
    }

    fn topology_changed(&self, path: &Path) -> bool {
        path.file_name()
            .is_some_and(|s| s == ".gitignore" || s == ".git" || s == "exclude" || s == "commondir")
            || path.is_dir()
            || self.directories.contains(path)
            || self.watches.iter().any(|(watched, _)| watched == path)
    }

    fn watch_paths(&self) -> Result<Vec<(PathBuf, RecursiveMode)>> {
        let mut paths = vec![];
        #[cfg(target_os = "macos")]
        paths.push((self.path.clone(), RecursiveMode::Recursive));
        #[cfg(not(target_os = "macos"))]
        paths.extend(
            self.directories
                .iter()
                .cloned()
                .map(|p| (p, RecursiveMode::NonRecursive)),
        );
        // Watch the parent to see repository removal/atomic replacement.
        #[cfg(not(target_os = "macos"))]
        if let Some(parent) = self.path.parent() {
            paths.push((parent.into(), RecursiveMode::NonRecursive));
        }
        for git in &self.metadata {
            paths.push((git.clone(), RecursiveMode::NonRecursive));
            for child in ["refs", "info"] {
                let child = git.join(child);
                if child.is_dir() {
                    for entry in ignore::WalkBuilder::new(child)
                        .hidden(false)
                        .standard_filters(false)
                        .build()
                    {
                        let entry = entry?;
                        if entry.file_type().is_some_and(|t| t.is_dir()) {
                            paths.push((entry.path().into(), RecursiveMode::NonRecursive));
                        }
                        if paths.len() > MAX_DIRECTORIES {
                            bail!("too many metadata directories");
                        }
                    }
                }
            }
        }
        Ok(paths)
    }
}

struct Changes {
    roots: RwLock<Vec<Arc<Root>>>,
    pending: Mutex<BTreeSet<PathBuf>>,
    wake: Notify,
    topology: Mutex<BTreeSet<PathBuf>>,
}

impl Changes {
    #[cfg(target_os = "macos")]
    fn parent_changed(&self, parent: &Path) {
        // A vnode directory event has no child name. Only invalidate a repository
        // if its own identity changed, not when a sibling build creates files.
        let paths: Vec<_> = self
            .roots
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .iter()
            .filter(|root| root.path.parent() == Some(parent))
            .filter(|root| {
                std::fs::metadata(&root.path)
                    .map(|m| (m.dev(), m.ino()) != root.identity)
                    .unwrap_or(true)
            })
            .map(|root| root.path.clone())
            .collect();
        for path in paths {
            self.record(Ok(notify::Event::new(EventKind::Modify(
                notify::event::ModifyKind::Any,
            ))
            .add_path(path)));
        }
    }

    fn record(&self, event: notify::Result<notify::Event>) {
        if event
            .as_ref()
            .is_ok_and(|event| matches!(event.kind, EventKind::Access(_)))
        {
            return;
        }
        let all = event
            .as_ref()
            .map_or(true, |e| e.need_rescan() || e.paths.is_empty());
        let mut pending = self.pending.lock().unwrap_or_else(|e| e.into_inner());
        let roots = self.roots.read().unwrap_or_else(|e| e.into_inner());
        for root in roots.iter() {
            let paths = event
                .as_ref()
                .ok()
                .map(|e| e.paths.as_slice())
                .unwrap_or_default();
            if all || paths.iter().any(|p| root.interested(p)) {
                pending.insert(root.requested.clone());
                if all
                    || paths
                        .iter()
                        .any(|p| root.interested(p) && root.topology_changed(p))
                {
                    self.topology
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .insert(root.requested.clone());
                }
            }
        }
        if !pending.is_empty() {
            self.wake.notify_one();
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct WatchStamp {
    mode: RecursiveMode,
    device: u64,
    inode: u64,
}

pub struct GitWatch {
    paths: Vec<PathBuf>,
    watcher: RecommendedWatcher,
    watched: HashMap<PathBuf, WatchStamp>,
    changes: Arc<Changes>,
    worker: tokio::task::JoinHandle<()>,
    root_loads: usize,
    registrations: usize,
    #[cfg(target_os = "macos")]
    parents: parent::ParentWatch,
}

impl Drop for GitWatch {
    fn drop(&mut self) {
        self.worker.abort();
    }
}

impl GitWatch {
    pub fn replace(
        previous: Option<Self>,
        mut paths: Vec<PathBuf>,
        events: broadcast::Sender<Event>,
    ) -> (Option<Self>, Result<()>) {
        paths.sort();
        paths.dedup();
        if paths.is_empty() {
            return (None, Ok(()));
        }
        if let Some(mut watch) = previous {
            let result = watch.update(paths);
            return (Some(watch), result);
        }
        match Self::new(paths, events) {
            Ok(watch) => (Some(watch), Ok(())),
            Err(error) => (None, Err(error)),
        }
    }

    fn new(paths: Vec<PathBuf>, events: broadcast::Sender<Event>) -> Result<Self> {
        let changes = Arc::new(Changes {
            roots: RwLock::new(vec![]),
            pending: Mutex::new(BTreeSet::new()),
            wake: Notify::new(),
            topology: Mutex::new(BTreeSet::new()),
        });
        let callback = changes.clone();
        let watcher = notify::recommended_watcher(move |event| callback.record(event))?;
        let task_changes = changes.clone();
        let worker = tokio::spawn(async move {
            loop {
                task_changes.wake.notified().await;
                tokio::time::sleep(Duration::from_millis(500)).await;
                let paths = std::mem::take(
                    &mut *task_changes
                        .pending
                        .lock()
                        .unwrap_or_else(|e| e.into_inner()),
                );
                if !paths.is_empty() {
                    let _ = events.send(Event::GitChanged {
                        paths: paths.into_iter().collect(),
                    });
                }
            }
        });
        let mut watch = Self {
            #[cfg(target_os = "macos")]
            parents: parent::ParentWatch::new(changes.clone())?,
            paths: vec![],
            watcher,
            watched: HashMap::new(),
            changes,
            worker,
            root_loads: 0,
            registrations: 0,
        };
        watch.update(paths)?;
        Ok(watch)
    }

    fn update(&mut self, paths: Vec<PathBuf>) -> Result<()> {
        let dirty = std::mem::take(
            &mut *self
                .changes
                .topology
                .lock()
                .unwrap_or_else(|e| e.into_inner()),
        );
        if self.paths == paths && dirty.is_empty() {
            return Ok(());
        }
        let result = self.update_roots(&paths, &dirty);
        if result.is_err() {
            // Failed replacements retain coverage and retry on the next request.
            // Events arriving while roots are loaded remain in topology as well.
            self.changes
                .topology
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .extend(dirty);
        } else {
            self.paths = paths;
        }
        result
    }

    fn update_roots(&mut self, paths: &[PathBuf], dirty: &BTreeSet<PathBuf>) -> Result<()> {
        if paths.len() > MAX_ROOTS {
            bail!("too many watched repositories");
        }
        let previous = self
            .changes
            .roots
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .clone();
        let mut roots = Vec::with_capacity(paths.len());
        for path in paths {
            if let Some(root) = previous
                .iter()
                .find(|root| &root.requested == path && !dirty.contains(path))
            {
                roots.push(root.clone());
            } else {
                roots.push(Arc::new(Root::load(path.clone())?));
                self.root_loads += 1;
            }
        }
        let mut desired_modes = HashMap::new();
        for root in &roots {
            for (path, mode) in root.watches.iter().cloned() {
                desired_modes
                    .entry(path)
                    .and_modify(|old| {
                        if mode == RecursiveMode::Recursive {
                            *old = mode;
                        }
                    })
                    .or_insert(mode);
            }
        }
        // Recursive roots already cover their .git/ref paths. External worktree
        // metadata and parents outside that coverage keep their own watches.
        let recursive: Vec<_> = desired_modes
            .iter()
            .filter(|(_, mode)| **mode == RecursiveMode::Recursive)
            .map(|(path, _)| path.clone())
            .collect();
        #[cfg(target_os = "macos")]
        {
            let mut parents = HashMap::new();
            for root in &roots {
                if let Some(parent) = root.path.parent() {
                    if recursive.iter().any(|watched| parent.starts_with(watched)) {
                        continue;
                    }
                    let metadata = std::fs::metadata(parent)?;
                    parents.insert(parent.to_path_buf(), (metadata.dev(), metadata.ino()));
                }
            }
            self.parents.update(parents)?;
        }
        desired_modes.retain(|path, _| {
            !recursive
                .iter()
                .any(|parent| path != parent && path.starts_with(parent))
        });
        if desired_modes.len() > MAX_DIRECTORIES {
            bail!("watch directory budget exceeded");
        }
        let mut desired = HashMap::new();
        for (path, mode) in desired_modes {
            let metadata =
                std::fs::metadata(&path).with_context(|| format!("stat {}", path.display()))?;
            desired.insert(
                path,
                WatchStamp {
                    mode,
                    device: metadata.dev(),
                    inode: metadata.ino(),
                },
            );
        }
        let prior_paths: HashSet<_> = self.watched.keys().cloned().collect();
        let mut added: Vec<PathBuf> = vec![];
        // Never hold callback locks while stopping/starting native streams.
        for (path, stamp) in &desired {
            if self.watched.get(path) == Some(stamp) {
                continue;
            }
            if self.watched.remove(path).is_some() {
                let _ = self.watcher.unwatch(path);
            }
            if let Err(error) = self.watcher.watch(path, stamp.mode) {
                for added_path in added {
                    let _ = self.watcher.unwatch(&added_path);
                    self.watched.remove(&added_path);
                }
                self.changes
                    .topology
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .extend(self.paths.iter().cloned());
                return Err(error).with_context(|| format!("watch {}", path.display()));
            }
            if !prior_paths.contains(path) {
                added.push(path.clone());
            }
            self.watched.insert(path.clone(), *stamp);
            self.registrations += 1;
        }
        *self
            .changes
            .roots
            .write()
            .unwrap_or_else(|e| e.into_inner()) = roots;
        self.watched.retain(|path, _| {
            if desired.contains_key(path) {
                true
            } else {
                let _ = self.watcher.unwatch(path);
                false
            }
        });
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn initialize_repo(path: &Path) {
        std::fs::create_dir_all(path.join(".git/refs/heads")).unwrap();
        std::fs::create_dir_all(path.join("src")).unwrap();
        std::fs::create_dir_all(path.join("target/debug")).unwrap();
        std::fs::write(path.join(".gitignore"), "/target/\n*.log\n").unwrap();
    }

    fn repo() -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        initialize_repo(dir.path());
        dir
    }

    async fn observed_repo() -> tempfile::TempDir {
        #[cfg(not(target_os = "macos"))]
        {
            repo()
        }
        #[cfg(target_os = "macos")]
        {
            let dir = tempfile::tempdir().unwrap();
            let last_write = dir.path().canonicalize().unwrap().join(".gitignore");
            let (tx, rx) = tokio::sync::oneshot::channel();
            let mut ready = Some(tx);
            // FSEvents can assign/deliver initialization events after a new
            // stream starts. Confirm the fixture's last write was observed
            // before creating the watch whose idle behavior is under test.
            let mut setup =
                notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
                    if event.as_ref().is_ok_and(|event| {
                        matches!(
                            event.kind,
                            EventKind::Modify(notify::event::ModifyKind::Data(_))
                        ) && event.paths.iter().any(|path| path == &last_write)
                    }) {
                        if let Some(tx) = ready.take() {
                            let _ = tx.send(());
                        }
                    }
                })
                .unwrap();
            setup.watch(dir.path(), RecursiveMode::Recursive).unwrap();
            initialize_repo(dir.path());
            tokio::time::timeout(Duration::from_secs(5), rx)
                .await
                .unwrap()
                .unwrap();
            drop(setup);
            dir
        }
    }

    #[test]
    fn ignores_build_noise_but_keeps_source_and_git_metadata() {
        let dir = repo();
        let root = Root::load(dir.path().into()).unwrap();
        for path in [
            "src/main.rs",
            ".git/HEAD",
            ".git/index",
            ".git/refs/heads/main",
            ".gitignore",
        ] {
            assert!(root.interested(&root.path.join(path)), "{path}");
        }
        for path in [
            "target/debug/binary",
            "build.log",
            ".git/objects/ab/hash",
            ".git/index.lock",
            ".git/logs/HEAD",
        ] {
            assert!(!root.interested(&root.path.join(path)), "{path}");
        }
        assert!(!root.directories.contains(&root.path.join("target")));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_stream_does_not_watch_the_entire_repository_parent() {
        let dir = repo();
        let root = Root::load(dir.path().into()).unwrap();
        let parent = root.path.parent().unwrap();
        // FSEvents NonRecursive filters only after the daemon delivered the
        // whole subtree. The parent must use a true directory-only mechanism.
        assert!(
            !root.watches.iter().any(|(path, _)| path == parent),
            "FSEvents stream includes the repository parent: {parent:?}"
        );
    }

    #[test]
    fn access_does_not_loop_and_dropped_events_invalidate_all() {
        let dir = repo();
        let changes = Changes {
            roots: RwLock::new(vec![Arc::new(Root::load(dir.path().into()).unwrap())]),
            pending: Mutex::new(BTreeSet::new()),
            wake: Notify::new(),
            topology: Mutex::new(BTreeSet::new()),
        };
        changes.record(Ok(notify::Event::new(EventKind::Access(
            notify::event::AccessKind::Any,
        ))
        .add_path(dir.path().join("src/main.rs"))));
        assert!(changes.pending.lock().unwrap().is_empty());
        changes.record(Err(notify::Error::generic("overflow")));
        assert_eq!(changes.pending.lock().unwrap().len(), 1);
        assert_eq!(changes.topology.lock().unwrap().len(), 1);
    }

    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn parent_vnode_ignores_siblings_and_detects_repository_replacement() {
        let directory = tempfile::tempdir().unwrap();
        let base = directory.path().canonicalize().unwrap();
        let path = base.join("repo");
        std::fs::create_dir(&path).unwrap();
        let changes = Arc::new(Changes {
            roots: RwLock::new(vec![Arc::new(Root::load(path.clone()).unwrap())]),
            pending: Mutex::new(BTreeSet::new()),
            wake: Notify::new(),
            topology: Mutex::new(BTreeSet::new()),
        });
        let mut parent = parent::ParentWatch::new(changes.clone()).unwrap();
        let metadata = std::fs::metadata(&base).unwrap();
        parent
            .update(HashMap::from([(
                base.clone(),
                (metadata.dev(), metadata.ino()),
            )]))
            .unwrap();
        std::fs::create_dir(base.join("sibling-build")).unwrap();
        std::fs::write(base.join("sibling-build/object"), "noise").unwrap();
        assert!(
            tokio::time::timeout(Duration::from_millis(200), changes.wake.notified())
                .await
                .is_err()
        );
        std::fs::rename(&path, base.join("old-repo")).unwrap();
        std::fs::create_dir(&path).unwrap();
        tokio::time::timeout(Duration::from_secs(3), changes.wake.notified())
            .await
            .unwrap();
        assert!(changes.pending.lock().unwrap().contains(&path));
        assert!(changes.topology.lock().unwrap().contains(&path));
    }

    #[tokio::test]
    async fn real_writes_are_batched_and_releasing_watch_stops_events() {
        let dir = repo();
        let (tx, mut rx) = broadcast::channel(16);
        let watch = GitWatch::new(vec![dir.path().to_path_buf()], tx).unwrap();
        // macOS native streams start asynchronously.
        tokio::time::sleep(Duration::from_millis(250)).await;
        for i in 0..20 {
            std::fs::write(dir.path().join(format!("src/{i}.rs")), "x").unwrap();
        }
        let event = tokio::time::timeout(Duration::from_secs(5), rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(matches!(event, Event::GitChanged { paths } if paths == [dir.path()]));
        drop(watch);
        while rx.try_recv().is_ok() {}
        std::fs::write(dir.path().join("src/after.rs"), "x").unwrap();
        assert!(!matches!(
            tokio::time::timeout(Duration::from_millis(900), rx.recv()).await,
            Ok(Ok(_))
        ));
    }
    #[tokio::test]
    async fn ignored_writes_and_idle_do_not_emit_refreshes() {
        let dir = observed_repo().await;
        let (tx, mut rx) = broadcast::channel(16);
        let _watch = GitWatch::new(vec![dir.path().into()], tx).unwrap();
        assert!(
            tokio::time::timeout(Duration::from_millis(800), rx.recv())
                .await
                .is_err()
        );
        for i in 0..50 {
            std::fs::write(dir.path().join(format!("target/debug/{i}")), "output").unwrap();
        }
        std::fs::write(dir.path().join("build.log"), "log").unwrap();
        assert!(
            tokio::time::timeout(Duration::from_millis(1200), rx.recv())
                .await
                .is_err()
        );
    }

    #[tokio::test]
    async fn external_ref_change_targets_only_its_repository() {
        let a = repo();
        let b = repo();
        let common = repo();
        let metadata = common.path().canonicalize().unwrap().join(".git");
        let gitdir = metadata.join("worktrees/a");
        std::fs::create_dir_all(&gitdir).unwrap();
        std::fs::write(gitdir.join("commondir"), "../..\n").unwrap();
        std::fs::remove_dir_all(a.path().join(".git")).unwrap();
        std::fs::write(
            a.path().join(".git"),
            format!("gitdir: {}\n", gitdir.display()),
        )
        .unwrap();
        let root = Root::load(a.path().into()).unwrap();
        assert!(root.interested(&gitdir.join("HEAD")));
        assert!(root.interested(&metadata.join("refs/heads/main")));
        assert!(!root.interested(&metadata.join("objects/ab/hash")));
        let (tx, mut rx) = broadcast::channel(16);
        let _watch = GitWatch::new(vec![a.path().into(), b.path().into()], tx).unwrap();
        tokio::time::sleep(Duration::from_millis(250)).await;
        std::fs::write(metadata.join("refs/heads/main.lock"), "abc").unwrap();
        std::fs::rename(
            metadata.join("refs/heads/main.lock"),
            metadata.join("refs/heads/main"),
        )
        .unwrap();
        let event = tokio::time::timeout(Duration::from_secs(5), rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(matches!(event, Event::GitChanged { paths } if paths == [a.path()]));
    }
    #[tokio::test]
    async fn topology_refresh_reuses_unaffected_roots_and_native_registrations() {
        let repos: Vec<_> = (0..12).map(|_| repo()).collect();
        let paths: Vec<PathBuf> = repos.iter().map(|r| r.path().into()).collect();
        let (tx, _) = broadcast::channel(16);
        let mut watch = GitWatch::new(paths.clone(), tx).unwrap();
        let previous = watch.changes.roots.read().unwrap().clone();
        let loads = watch.root_loads;
        let registrations = watch.registrations;
        for _ in 0..20 {
            watch
                .changes
                .topology
                .lock()
                .unwrap()
                .insert(paths[0].clone());
            watch.update(paths.clone()).unwrap();
        }
        let roots = watch.changes.roots.read().unwrap();
        assert!(!Arc::ptr_eq(&previous[0], &roots[0]));
        for i in 1..paths.len() {
            assert!(Arc::ptr_eq(&previous[i], &roots[i]));
        }
        assert_eq!(watch.root_loads - loads, 20);
        assert_eq!(watch.registrations - registrations, 0);
        eprintln!(
            "METRIC git_watch roots={} refreshes=20 root_loads={} registrations={}",
            paths.len(),
            watch.root_loads - loads,
            watch.registrations - registrations
        );
        drop(roots);
        watch.update(paths.clone()).unwrap();
        assert_eq!(watch.root_loads - loads, 20);
        watch
            .changes
            .record(Err(notify::Error::generic("overflow")));
        watch.update(paths).unwrap();
        assert_eq!(watch.root_loads - loads, 32);
    }

    #[tokio::test]
    async fn changed_ignore_and_new_directory_update_filters_without_losing_events() {
        let dir = repo();
        let path = dir.path().canonicalize().unwrap();
        let (tx, mut rx) = broadcast::channel(16);
        let mut watch = GitWatch::new(vec![dir.path().into()], tx).unwrap();
        tokio::time::sleep(Duration::from_millis(300)).await;
        std::fs::write(path.join(".gitignore"), "*.log\n").unwrap();
        std::fs::create_dir_all(path.join("src/new/deep")).unwrap();
        watch
            .changes
            .topology
            .lock()
            .unwrap()
            .insert(dir.path().into());
        let registrations = watch.registrations;
        watch.update(vec![dir.path().into()]).unwrap();
        {
            let roots = watch.changes.roots.read().unwrap();
            assert!(roots[0].interested(&path.join("target/debug/output")));
            assert!(roots[0].interested(&path.join("src/new/deep/test.rs")));
            assert!(!roots[0].interested(&path.join("src/new/deep/test.log")));
        }
        #[cfg(target_os = "macos")]
        assert_eq!(watch.registrations, registrations);
        #[cfg(not(target_os = "macos"))]
        assert!(watch.registrations > registrations);
        // Drain the topology notification, then prove a fresh write is observed.
        tokio::time::sleep(Duration::from_millis(1800)).await;
        while rx.try_recv().is_ok() {}
        std::fs::write(path.join("src/new/deep/test.rs"), "new").unwrap();
        let event = tokio::time::timeout(Duration::from_secs(5), rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(matches!(event, Event::GitChanged { paths } if paths == [dir.path()]));
    }

    #[tokio::test]
    async fn failed_update_keeps_prior_coverage_and_atomic_root_replacement_rebinds() {
        let dir = repo();
        let path = dir.path().canonicalize().unwrap();
        let (tx, mut rx) = broadcast::channel(16);
        let mut watch = GitWatch::new(vec![path.clone()], tx.clone()).unwrap();
        let previous = watch.changes.roots.read().unwrap()[0].clone();
        assert!(
            watch
                .update(vec![path.clone(), path.join("missing")])
                .is_err()
        );
        assert_eq!(watch.paths, [path.clone()]);
        assert!(Arc::ptr_eq(
            &previous,
            &watch.changes.roots.read().unwrap()[0]
        ));
        let old = path.with_extension("old");
        std::fs::rename(&path, &old).unwrap();
        std::fs::create_dir_all(path.join("src")).unwrap();
        watch.changes.topology.lock().unwrap().insert(path.clone());
        let registrations = watch.registrations;
        watch.update(vec![path.clone()]).unwrap();
        assert!(watch.registrations > registrations);
        std::fs::remove_dir_all(old).unwrap();
        tokio::time::sleep(Duration::from_millis(1800)).await;
        while rx.try_recv().is_ok() {}
        std::fs::write(path.join("src/replaced.rs"), "replacement").unwrap();
        let event = tokio::time::timeout(Duration::from_secs(5), rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert!(matches!(event, Event::GitChanged { paths } if paths == [path]));
        let (empty, result) = GitWatch::replace(Some(watch), vec![], tx);
        assert!(result.is_ok() && empty.is_none());
    }
}
