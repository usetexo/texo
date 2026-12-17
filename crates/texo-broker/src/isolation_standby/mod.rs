//! Bounded, expiring, disposable CoW copies per broker. A checkout moves each
//! verified directory exactly once. Files, unsupported changes and misses use the
//! foreground copy path. No content is linked back to a previous session.
mod changes;
mod delta;
mod pool;
mod stamp;
pub(crate) use pool::Pool;

use super::{clone_entry, copy_items, is_same_volume, safe_delete_path, validate_isolation_source};
use std::collections::HashMap;
use std::ffi::{CStr, CString, OsString};
use std::fs::{self, DirBuilder, File};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock, mpsc};
use std::time::Duration;

use anyhow::{Result, ensure};
use stamp::{Stamp, stamp};

const TTL: Duration = Duration::from_secs(300);
type Seal = Arc<OnceLock<Option<Stamp>>>;

// Keep a bounded amount of optional per-entry information across all
// top-level trees. Dropping an index never drops a verification stamp.
#[derive(Default)]
struct Proofs {
    trees: HashMap<OsString, (stamp::Source, Seal)>,
    indexed_bytes: usize,
}

impl Proofs {
    fn insert(&mut self, name: OsString, (mut source, seal): (stamp::Source, Seal)) {
        const MAX_RETAINED: usize = 48 * 1024 * 1024;
        if let Some((old, _)) = self.trees.remove(&name) {
            self.indexed_bytes -= old.index.as_ref().map_or(0, |i| i.bytes);
        }
        if let Some(index) = &source.index {
            if index.bytes <= MAX_RETAINED - self.indexed_bytes {
                self.indexed_bytes += index.bytes;
            } else {
                source.index = None;
            }
        }
        self.trees.insert(name, (source, seal));
    }
}

#[derive(Default)]
struct Preparation {
    proofs: Mutex<Proofs>,
    claimed: AtomicBool,
}

pub(crate) struct Ready {
    source: PathBuf,
    scratch: PathBuf,
    entries: Arc<Preparation>,
    // The worker owns scratch until all the foreground copy workers finish.
    _lease: mpsc::Sender<()>,
    wake: mpsc::SyncSender<()>,
}

impl Drop for Ready {
    fn drop(&mut self) {
        let _ = self.wake.try_send(());
    }
}

impl Ready {
    pub(super) fn prioritize_large_trees(&self, items: &mut [(PathBuf, PathBuf)]) -> bool {
        let proofs = self.entries.proofs.lock().unwrap();
        if !proofs.trees.values().any(|(v, _)| v.stamp.helpers() > 0) {
            return false;
        }
        items.sort_by_cached_key(|(src, _)| {
            std::cmp::Reverse(
                src.file_name()
                    .and_then(|name| proofs.trees.get(name))
                    .map_or(0, |(v, _)| v.stamp.entries),
            )
        });
        true
    }

    pub(super) fn move_if_current(&self, src: &Path, dest: &Path) -> bool {
        let Some((spare, before, current)) = self.verified_spare(src) else {
            return false;
        };
        if before.stamp != current.stamp
            && let Err(err) = delta::repair(src, &spare, &before, &current)
        {
            tracing::debug!("Standby patch skipped: {err}");
            return false;
        }
        fs::rename(spare, dest).is_ok()
    }

    fn verified_spare(&self, src: &Path) -> Option<(PathBuf, stamp::Source, stamp::Source)> {
        let name = src.file_name()?;
        let (before, seal) = self
            .entries
            .proofs
            .lock()
            .unwrap()
            .trees
            .get(name)
            .cloned()?;
        let spare = self.scratch.join(name);
        // Source and candidate are independent trees. A clone already underway
        // can finish while we revalidate the source that the user selected.
        let current = std::thread::scope(|scope| {
            let sealed = scope.spawn(|| {
                seal.wait()
                    .is_some_and(|expected| stamp::verify(&spare, expected, None))
            });
            let current = stamp::recheck(src, &before, None).ok();
            sealed.join().unwrap_or(false).then_some(current).flatten()
        })?;
        Some((spare, before, current))
    }
}

#[derive(Default)]
struct Slot {
    index: usize,
    rank: std::sync::atomic::AtomicUsize,
    worker: Mutex<Worker>,
    wake: Condvar,
}

#[derive(Default)]
struct Worker {
    retiring: bool,
    last_hint: Option<std::time::Instant>,
    revisits: u8,
    source: Option<PathBuf>,
    next: Option<PathBuf>,
    requested: bool,
    ready: Option<Ready>,
}

fn lock_cache(cache: &Path) -> Result<File> {
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_DIRECTORY)
        .open(cache)?;
    let meta = file.metadata()?;
    ensure!(
        meta.uid() == unsafe { libc::geteuid() } && meta.mode() & 0o077 == 0,
        "standby root is not private"
    );
    file.try_lock()?;
    Ok(file)
}

// Called with the private cache locked. A killed worker may also leave the
// intermediate directory used by safe_delete_path during a recursive removal.
fn discard_old(cache: &Path) -> Result<()> {
    for entry in fs::read_dir(cache)? {
        let entry = entry?;
        let name = entry.file_name();
        if name == "tree"
            || name == "refresh"
            || name
                .as_bytes()
                .starts_with(super::DELETING_PREFIX.as_bytes())
        {
            safe_delete_path(&entry.path(), None, None)?;
        }
    }
    Ok(())
}

impl Slot {
    fn recover(cache: PathBuf) {
        if cache.is_dir() {
            let _ = std::thread::Builder::new()
                .name("isolation-recover".into())
                .spawn(move || {
                    if let Ok(_lock) = lock_cache(&cache) {
                        let _ = discard_old(&cache);
                    }
                });
        }
    }

    pub(super) fn take(&self, source: &Path) -> Option<Ready> {
        let mut guard = self.worker.lock().ok()?;
        let ready = guard.ready.take_if(|ready| ready.source == source)?;
        guard.requested = false;
        ready.entries.claimed.store(true, Ordering::Release);
        let _ = ready.wake.try_send(());
        Some(ready)
    }

    // A refill competes with the session host and Agent for the same volume.
    // Give the current launch a head start. Opening another picker wakes us.
    fn yield_to_launch(&self) {
        let worker = self.worker.lock().unwrap();
        let (mut worker, _) = self
            .wake
            .wait_timeout_while(worker, Duration::from_secs(1), |w| {
                !w.requested && w.next.is_none() && !w.retiring
            })
            .unwrap();
        worker.requested = false;
    }

    fn start(self: &Arc<Self>, data: PathBuf, source: PathBuf, refill: bool) {
        let mut worker = self.worker.lock().unwrap();
        let retired = std::mem::take(&mut worker.retiring);
        worker.last_hint = Some(std::time::Instant::now());
        if worker.source.is_some() {
            if refill {
                return;
            }
            worker.requested = true;
            self.wake.notify_one();
            if retired || worker.next.is_some() || worker.source.as_ref() != Some(&source) {
                worker.revisits = 0;
                worker.next = Some(source);
                if let Some(ready) = worker.ready.take() {
                    ready.entries.claimed.store(true, Ordering::Release);
                }
            } else {
                worker.revisits = worker.revisits.saturating_add(1);
            }
            return;
        }
        worker.revisits = 0;
        worker.requested = false;
        worker.source = Some(source.clone());
        let pool = self.clone();
        if std::thread::Builder::new()
            .name("isolation-standby".into())
            .spawn(move || {
                if refill {
                    pool.yield_to_launch();
                }
                let mut source = source;
                loop {
                    if let Err(e) = pool.run(&data, &source, TTL) {
                        tracing::debug!("Workspace standby unavailable: {e:#}");
                    }
                    let mut worker = pool.worker.lock().unwrap();
                    worker.source = worker.next.take();
                    let Some(next) = &worker.source else { break };
                    source = next.clone();
                }
            })
            .is_err()
        {
            worker.source = None;
        }
    }

    fn run(&self, data: &Path, source: &Path, ttl: Duration) -> Result<()> {
        ensure!(
            source.is_absolute() && source.is_dir(),
            "invalid standby source"
        );
        let source = source.canonicalize()?;
        validate_isolation_source(&source, data)?;
        ensure!(is_same_volume(&source, data), "non-local copy root");
        let path = CString::new(source.as_os_str().as_bytes())?;
        let mut volume = std::mem::MaybeUninit::<libc::statfs>::uninit();
        ensure!(
            unsafe { libc::statfs(path.as_ptr(), volume.as_mut_ptr()) } == 0,
            "statfs"
        );
        let volume = unsafe { volume.assume_init() };
        ensure!(
            unsafe { CStr::from_ptr(volume.f_fstypename.as_ptr()) }.to_bytes() == b"apfs",
            "not APFS"
        );
        let cache = self.cache(data);
        DirBuilder::new()
            .mode(0o700)
            .recursive(true)
            .create(&cache)?;
        let canonical_cache = cache.canonicalize()?;
        ensure!(
            !canonical_cache.starts_with(&source) && !source.starts_with(&canonical_cache),
            "standby cannot be its own source"
        );
        let _lock = lock_cache(&cache)?;
        discard_old(&cache)?;
        let scratch = cache.join("tree");
        loop {
            // Each refill is optional. Avoid speculative allocation on a full disk.
            ensure!(
                self.rank.load(Ordering::Relaxed) < pool::budget(data),
                "low disk space"
            );
            // Starting an FSEvents stream can block. Keep the foreground
            // checkout lock free, and subscribe before scanning.
            let (changes, wake) = changes::Changes::new(&source);
            let mut worker = self.worker.lock().unwrap();
            if worker.retiring || worker.next.is_some() {
                return Ok(());
            }
            DirBuilder::new().mode(0o700).create(&scratch)?;
            let entries = Arc::new(Preparation::default());
            let (lease, done) = mpsc::channel();
            worker.ready = Some(Ready {
                source: source.clone(),
                scratch: scratch.clone(),
                entries: entries.clone(),
                _lease: lease,
                wake,
            });
            drop(worker);
            let prepared = copy_items(&source, &scratch, None, |src, dst| {
                if entries.claimed.load(Ordering::Acquire) {
                    return Ok(());
                }
                if let Ok(before) = stamp::source(src, Some(&entries.claimed), 0) {
                    let seal = Seal::default();
                    {
                        let mut proofs = entries.proofs.lock().unwrap();
                        if entries.claimed.load(Ordering::Acquire) {
                            return Ok(());
                        }
                        proofs.insert(src.file_name().unwrap().to_owned(), (before, seal.clone()));
                    }
                    // No byte-copy fallback for speculative work. Always wake any checkout.
                    let sealed = clone_entry(src, dst).ok().and_then(|()| stamp(dst).ok());
                    let _ = seal.set(sealed);
                }
                Ok(())
            });
            tracing::debug!("CoW standby ready");
            if prepared.is_ok() {
                changes.maintain(self, data, &source, &scratch, &entries, ttl);
            }
            drop(changes);
            let expired = self.worker.lock().unwrap().ready.take().is_some();
            // On a timeout concurrent with checkout, wait for that checkout to
            // release its lease before touching the private directory.
            let _ = done.recv();
            if !expired && self.worker.lock().unwrap().next.is_none() {
                self.yield_to_launch();
            }
            safe_delete_path(&scratch, None, None)?;
            if expired || prepared.is_err() {
                return prepared;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};
    use std::time::Instant;

    fn eventually(mut check: impl FnMut() -> bool) {
        let deadline = Instant::now() + Duration::from_secs(12);
        while !check() {
            assert!(Instant::now() < deadline, "timed out waiting for standby");
            std::thread::sleep(Duration::from_millis(20));
        }
    }

    #[test]
    fn live_events_refresh_only_changed_tree_and_refill_after_handoff() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let data = root.join("data");
        let src = root.join("src");
        let tree = data.join("isolation-standby/tree");
        fs::create_dir(&data).unwrap();
        for name in ["stable", "active"] {
            fs::create_dir_all(src.join(name)).unwrap();
            fs::write(src.join(name).join("file"), "one").unwrap();
        }
        fs::write(src.join("active/sibling"), "unchanged").unwrap();
        let pool = Pool::default();
        pool.warm(data.clone(), src.clone());
        eventually(|| tree.join("stable/file").is_file() && tree.join("active/file").is_file());
        let stable = fs::metadata(tree.join("stable")).unwrap().ino();
        let old = fs::metadata(tree.join("active")).unwrap().ino();
        let sibling = fs::metadata(tree.join("active/sibling")).unwrap().ino();
        let original = fs::metadata(tree.join("active/file")).unwrap().ino();
        fs::write(src.join("active/file"), "two").unwrap();
        eventually(|| fs::read(tree.join("active/file")).is_ok_and(|v| v == b"two"));
        let updated = fs::metadata(tree.join("active")).unwrap().ino();
        assert_eq!(updated, old);
        assert_ne!(
            fs::metadata(tree.join("active/file")).unwrap().ino(),
            original
        );
        assert_eq!(
            fs::metadata(tree.join("active/sibling")).unwrap().ino(),
            sibling
        );
        assert_eq!(fs::metadata(tree.join("stable")).unwrap().ino(), stable);
        let ready = pool.take(&src).unwrap();
        let dst = root.join("first");
        super::super::create_cow_copy(&src, &dst, Some(&ready)).unwrap();
        assert_eq!(fs::metadata(dst.join("active")).unwrap().ino(), updated);
        assert!(pool.take(&src).is_none());
        drop(ready);
        fs::write(dst.join("active/file"), "private").unwrap();
        eventually(|| tree.join("stable/file").is_file() && tree.join("active/file").is_file());
        // A checkout that beats event delivery must still see the latest write.
        fs::write(src.join("active/file"), "three").unwrap();
        let second = pool.take(&src).unwrap();
        let next = root.join("second");
        super::super::create_cow_copy(&src, &next, Some(&second)).unwrap();
        assert_eq!(fs::read(next.join("active/file")).unwrap(), b"three");
        assert_eq!(fs::read(dst.join("active/file")).unwrap(), b"private");
        drop(second);
        drop(pool);
        eventually(|| !tree.exists());
    }

    #[tokio::test]
    async fn broker_warm_and_prepare_use_same_spare_and_keep_state() {
        use super::super::{Action, Broker, IsolationSpec, PreparedIsolation};
        use texo_proto::broker::{Request, Response};
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let data = root.join("data");
        let source = root.join("work");
        fs::create_dir(&data).unwrap();
        fs::create_dir_all(source.join(".work-state")).unwrap();
        fs::write(source.join(".work-state/record"), "preserved").unwrap();
        fs::create_dir_all(source.join("node_modules")).unwrap();
        let broker = Broker::new(crate::state::Workspace::default(), data.join("state.json"));
        broker
            .try_handle(Request::SessionCleanup {
                control: Action::WarmIsolated {
                    source: source.clone(),
                },
            })
            .await
            .unwrap();
        let spare = data.join("isolation-standby/tree/.work-state");
        eventually(|| spare.join("record").is_file());
        let id = fs::metadata(&spare).unwrap().ino();
        let Response::SessionCleanup { result } = broker
            .try_handle(Request::SessionCleanup {
                control: Action::PrepareIsolated {
                    source: source.clone(),
                    spec: IsolationSpec::default(),
                    label: None,
                },
            })
            .await
            .unwrap()
        else {
            panic!("expected prepared workspace")
        };
        let prepared: PreparedIsolation = serde_json::from_value(result).unwrap();
        assert!(prepared.path.starts_with(data.join("sandboxes")));
        assert_eq!(
            fs::metadata(prepared.path.join(".work-state"))
                .unwrap()
                .ino(),
            id
        );
        assert_eq!(
            fs::read(prepared.path.join(".work-state/record")).unwrap(),
            b"preserved"
        );
        assert!(!prepared.path.join("node_modules").exists());
        assert_eq!(prepared.managed.source.as_deref(), Some(source.as_path()));
        drop(broker);
        eventually(|| !data.join("isolation-standby/tree").exists());
    }

    #[test]
    fn expiry_removes_an_unused_copy_without_touching_the_source() {
        let temp = tempfile::tempdir().unwrap();
        let source = temp.path().join("source");
        let data = temp.path().join("data");
        fs::create_dir_all(source.join("project")).unwrap();
        fs::create_dir(&data).unwrap();
        fs::write(source.join("project/file"), "live").unwrap();
        let pool = Slot::default();
        pool.run(&data, &source, Duration::from_millis(10)).unwrap();
        assert!(pool.take(&source.canonicalize().unwrap()).is_none());
        assert!(!data.join("isolation-standby/tree").exists());
        assert_eq!(fs::read(source.join("project/file")).unwrap(), b"live");
    }

    #[test]
    fn checkout_revalidates_source_and_spare_and_transfers_only_once() {
        let temp = tempfile::tempdir().unwrap();
        let data = temp.path().join("data");
        let source = temp.path().join("workspace");
        fs::create_dir(&data).unwrap();
        for item in [
            "unchanged",
            "edited",
            "added",
            "removed",
            "renamed",
            "mode",
            "tampered",
            "link",
        ] {
            let path = source.join(item).join("nested");
            fs::create_dir_all(&path).unwrap();
            fs::write(path.join("file"), "first").unwrap();
        }
        symlink("missing", source.join("link/symlink")).unwrap();
        let source = source.canonicalize().unwrap();
        let pool = Arc::new(Slot::default());
        let cache = data.join("isolation-standby/tree");
        let worker = {
            let pool = pool.clone();
            let source = source.clone();
            std::thread::spawn(move || pool.run(&data, &source, Duration::from_millis(250)))
        };
        let deadline = Instant::now() + Duration::from_secs(10);
        let ready = loop {
            let complete = pool
                .worker
                .lock()
                .unwrap()
                .ready
                .as_ref()
                .is_some_and(|ready| {
                    let proofs = ready.entries.proofs.lock().unwrap();
                    proofs.trees.len() == 8
                        && proofs.trees.values().all(|(_, seal)| seal.get().is_some())
                });
            if complete {
                break pool.take(&source).unwrap();
            }
            assert!(Instant::now() < deadline, "standby was never prepared");
            std::thread::sleep(Duration::from_millis(10));
        };
        assert!(pool.take(&source).is_none());
        let reused = [
            "unchanged",
            "edited/nested",
            "added",
            "removed/nested",
            "renamed/nested",
            "mode/nested",
            "link",
        ]
        .map(|name| (name, fs::metadata(cache.join(name)).unwrap().ino()));
        fs::write(source.join("edited/nested/file"), "other").unwrap();
        fs::write(source.join("added/new"), "live").unwrap();
        fs::remove_file(source.join("removed/nested/file")).unwrap();
        fs::rename(
            source.join("renamed/nested/file"),
            source.join("renamed/nested/new"),
        )
        .unwrap();
        fs::set_permissions(
            source.join("mode/nested/file"),
            fs::Permissions::from_mode(0o730),
        )
        .unwrap();
        fs::write(ready.scratch.join("tampered/nested/file"), "stale").unwrap();
        fs::remove_file(source.join("link/symlink")).unwrap();
        symlink("changed", source.join("link/symlink")).unwrap();
        fs::create_dir(source.join("late")).unwrap();
        fs::write(source.join("plain"), "latest").unwrap();

        let dst = temp.path().join("out");
        super::super::create_cow_copy(&source, &dst, Some(&ready)).unwrap();
        for (name, inode) in reused {
            assert_eq!(fs::metadata(dst.join(name)).unwrap().ino(), inode, "{name}");
        }
        assert_eq!(fs::read(dst.join("edited/nested/file")).unwrap(), b"other");
        assert_eq!(fs::read(dst.join("added/new")).unwrap(), b"live");
        assert!(!dst.join("removed/nested/file").exists());
        assert!(!dst.join("renamed/nested/file").exists());
        assert!(dst.join("renamed/nested/new").exists());
        assert_eq!(
            fs::metadata(dst.join("mode/nested/file")).unwrap().mode() & 0o777,
            0o730
        );
        assert_eq!(
            fs::read(dst.join("tampered/nested/file")).unwrap(),
            b"first"
        );
        assert_eq!(
            fs::read_link(dst.join("link/symlink")).unwrap(),
            Path::new("changed")
        );
        assert!(dst.join("late").is_dir());
        assert_eq!(fs::read(dst.join("plain")).unwrap(), b"latest");
        fs::write(dst.join("unchanged/nested/file"), "mine").unwrap();
        assert_eq!(
            fs::read(source.join("unchanged/nested/file")).unwrap(),
            b"first"
        );
        drop(ready);
        worker.join().unwrap().unwrap();
        assert!(!cache.exists());
    }
}

#[cfg(test)]
mod benchmark;
