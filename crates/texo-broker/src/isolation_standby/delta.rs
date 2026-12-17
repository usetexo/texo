//! Reconcile two full source scans against an independently verified spare.
//! Only scan-derived single components reach the *at calls. A failed patch
//! invalidates the whole candidate, including any work already done.
use super::stamp::{self, Source};
use anyhow::{Context, Result, ensure};
use rustix::fs::{AtFlags, Mode, OFlags, RenameFlags, openat, renameat_with, unlinkat};
use std::collections::{BTreeMap, HashMap};
use std::ffi::{CStr, CString};
use std::fs::{File, Metadata};
use std::os::fd::AsRawFd;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::sync::Arc;

const MAX_INDEX_BYTES: usize = 24 * 1024 * 1024;
const MAX_CHANGES: usize = 256;

pub(super) struct Member {
    pub name: CString,
    pub directory: Option<u64>,
    pub fingerprint: [u8; 32],
}

impl Member {
    // Approximate record, vector slack and name allocation for eviction.
    pub(super) fn estimated_bytes(name: &CStr) -> usize {
        name.to_bytes().len() + 96
    }
}

struct Listing {
    bytes: usize,
    digest: [u8; 32],
    members: Vec<Member>,
}

pub(super) struct Index {
    root: Metadata,
    dirs: HashMap<u64, Arc<Listing>>,
    pub(super) bytes: usize,
}

impl Index {
    pub(super) fn new(root: &Metadata) -> Self {
        Self {
            root: root.clone(),
            dirs: HashMap::new(),
            bytes: 0,
        }
    }

    pub(super) fn complete(&self) -> bool {
        self.bytes <= MAX_INDEX_BYTES
    }

    pub(super) fn reserve(&mut self, bytes: usize) -> bool {
        self.bytes = self.bytes.saturating_add(bytes);
        self.complete()
    }

    pub(super) fn insert(&mut self, ino: u64, digest: [u8; 32], members: Vec<Member>) {
        let bytes = members
            .iter()
            .map(|m| Member::estimated_bytes(&m.name))
            .sum();
        self.add(
            ino,
            Arc::new(Listing {
                bytes,
                digest,
                members,
            }),
        );
    }

    fn add(&mut self, ino: u64, listing: Arc<Listing>) {
        if self.reserve(128) && self.dirs.insert(ino, listing).is_some() {
            self.bytes = usize::MAX;
        }
    }

    pub(super) fn reuse(&mut self, old: &Self, ino: u64, digest: [u8; 32]) -> bool {
        if !self.complete() {
            return true;
        }
        let Some(listing) = old.dirs.get(&ino).filter(|d| d.digest == digest) else {
            return false;
        };
        if self.reserve(listing.bytes) {
            self.add(ino, listing.clone());
        }
        true
    }

    pub(super) fn merge(&mut self, other: Option<Self>) {
        let Some(other) = other else {
            self.bytes = usize::MAX;
            return;
        };
        if self.reserve(other.bytes) {
            let expected = self.dirs.len() + other.dirs.len();
            self.dirs.extend(other.dirs);
            if self.dirs.len() != expected {
                self.bytes = usize::MAX;
            }
        }
    }
}

struct Patch<'a> {
    path: Vec<&'a CStr>,
    ino: u64,
    digest: [u8; 32],
    remove: Vec<&'a Member>,
    copy: Vec<&'a CStr>,
}

struct Plan<'a> {
    old: &'a Index,
    new: &'a Index,
    changes: usize,
    patches: Vec<Patch<'a>>,
}

impl<'a> Plan<'a> {
    fn visit(&mut self, ino: u64, path: &mut Vec<&'a CStr>, metadata_changed: bool) -> Result<()> {
        ensure!(path.len() <= 128);
        let old = self.old.dirs.get(&ino).context("missing old directory")?;
        let new = self.new.dirs.get(&ino).context("missing new directory")?;
        if old.digest == new.digest && !metadata_changed {
            // A write deep in the tree need not change any ancestor record.
            for m in &new.members {
                if let Some(child) = m.directory {
                    path.push(&m.name);
                    self.visit(child, path, false)?;
                    path.pop();
                }
            }
            return Ok(());
        }
        let mut patch = Patch {
            path: path.clone(),
            ino,
            digest: new.digest,
            remove: vec![],
            copy: vec![],
        };
        let mut previous: BTreeMap<_, _> =
            old.members.iter().map(|m| (m.name.as_c_str(), m)).collect();
        for member in &new.members {
            let name = member.name.as_c_str();
            let prior = previous.remove(name);
            if let Some(child) = member.directory
                && let Some(p) = prior
                && p.directory == Some(child)
            {
                path.push(name);
                self.visit(child, path, p.fingerprint != member.fingerprint)?;
                path.pop();
                continue;
            }
            if prior.is_some_and(|p| p.fingerprint == member.fingerprint) {
                continue;
            }
            patch.remove.extend(prior);
            patch.copy.push(name);
        }
        patch.remove.extend(previous.into_values());
        self.changes += 1 + patch.remove.len() + patch.copy.len();
        ensure!(self.changes <= MAX_CHANGES);
        self.patches.push(patch);
        Ok(())
    }
}

fn directory(root: &Path, path: &[&CStr]) -> Result<File> {
    let flags = OFlags::RDONLY | OFlags::DIRECTORY | OFlags::CLOEXEC | OFlags::NOFOLLOW;
    let mut fd = rustix::fs::open(root, flags, Mode::empty())?;
    for &name in path {
        fd = openat(&fd, name, flags, Mode::empty())?;
    }
    Ok(fd.into())
}

pub(super) fn repair(src: &Path, spare: &Path, before: &Source, current: &Source) -> Result<()> {
    let old = before.index.as_deref().context("no baseline index")?;
    let new = current.index.as_deref().context("no current index")?;
    ensure!(old.root.dev() == new.root.dev() && old.root.ino() == new.root.ino());
    let mut plan = Plan {
        old,
        new,
        changes: 0,
        patches: vec![],
    };
    let changed =
        old.root.ctime() != new.root.ctime() || old.root.ctime_nsec() != new.root.ctime_nsec();
    plan.visit(new.root.ino(), &mut vec![], changed)?;
    ensure!(!plan.patches.is_empty());
    for patch in plan.patches {
        let from = directory(src, &patch.path)?;
        let to = directory(spare, &patch.path)?;
        let meta = from.metadata()?;
        ensure!(meta.dev() == new.root.dev() && meta.ino() == patch.ino);
        for m in patch.remove {
            if m.directory.is_some() {
                // Park removed subtrees in private scratch for lease cleanup.
                let scratch = directory(spare.parent().unwrap(), &[])?;
                let trash = format!(
                    "{}{}",
                    super::super::DELETING_PREFIX,
                    super::super::short_rand_hex()
                );
                renameat_with(
                    &to,
                    m.name.as_c_str(),
                    &scratch,
                    trash.as_str(),
                    RenameFlags::NOREPLACE,
                )?;
            } else {
                unlinkat(&to, m.name.as_c_str(), AtFlags::empty())?;
            }
        }
        for name in patch.copy {
            const CLONE_NOFOLLOW: u32 = 1;
            // SAFETY: scanned names are single NUL-terminated components and
            // both parent descriptors stay open throughout the operation.
            if unsafe {
                libc::clonefileat(
                    from.as_raw_fd(),
                    name.as_ptr(),
                    to.as_raw_fd(),
                    name.as_ptr(),
                    CLONE_NOFOLLOW,
                )
            } != 0
            {
                return Err(std::io::Error::last_os_error().into());
            }
        }
        // Preserve directory metadata (including ACLs and extended attributes)
        // after creating or unlinking entries, without following a path again.
        if unsafe {
            libc::fcopyfile(
                from.as_raw_fd(),
                to.as_raw_fd(),
                std::ptr::null_mut(),
                libc::COPYFILE_METADATA,
            )
        } != 0
        {
            return Err(std::io::Error::last_os_error().into());
        }
        ensure!(stamp::listing(&from)? == patch.digest);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::super::clone_entry;
    use super::*;
    use std::fs;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn nested_moves_and_type_changes_preserve_unrelated_files() {
        let temp = tempfile::tempdir().unwrap();
        let src = temp.path().join("source");
        let spare = temp.path().join("spare");
        fs::create_dir_all(src.join("a/move")).unwrap();
        fs::create_dir_all(src.join("b")).unwrap();
        fs::write(src.join("a/move/file"), "payload").unwrap();
        fs::write(src.join("a/stable"), "keep").unwrap();
        fs::write(src.join("b/entry"), "old").unwrap();
        let old = stamp::source(&src, None, 0).unwrap();
        clone_entry(&src, &spare).unwrap();
        let saved = fs::metadata(spare.join("a/stable")).unwrap().ino();
        fs::rename(src.join("a/move"), src.join("b/moved")).unwrap();
        fs::remove_file(src.join("b/entry")).unwrap();
        fs::create_dir(src.join("b/entry")).unwrap();
        fs::write(src.join("b/entry/new"), "new").unwrap();
        fs::set_permissions(src.join("a"), fs::Permissions::from_mode(0o750)).unwrap();
        let new = stamp::recheck(&src, &old, None).unwrap();
        repair(&src, &spare, &old, &new).unwrap();
        assert_eq!(fs::metadata(spare.join("a/stable")).unwrap().ino(), saved);
        assert!(!spare.join("a/move").exists());
        assert_eq!(fs::read(spare.join("b/moved/file")).unwrap(), b"payload");
        assert_eq!(fs::read(spare.join("b/entry/new")).unwrap(), b"new");
        for path in ["a", "b"] {
            let a = fs::metadata(src.join(path)).unwrap();
            let b = fs::metadata(spare.join(path)).unwrap();
            assert_eq!(a.mode(), b.mode());
            assert_eq!(a.modified().unwrap(), b.modified().unwrap());
        }
    }

    #[test]
    fn excessive_changes_decline_before_touching_the_spare() {
        let temp = tempfile::tempdir().unwrap();
        let src = temp.path().join("source");
        let spare = temp.path().join("spare");
        fs::create_dir(&src).unwrap();
        fs::write(src.join("file"), "old").unwrap();
        let old = stamp::source(&src, None, 0).unwrap();
        clone_entry(&src, &spare).unwrap();
        let seal = stamp::stamp(&spare).unwrap();
        fs::write(src.join("file"), "new").unwrap();
        for i in 0..MAX_CHANGES {
            fs::write(src.join(i.to_string()), "new").unwrap();
        }
        let new = stamp::recheck(&src, &old, None).unwrap();
        assert!(repair(&src, &spare, &old, &new).is_err());
        assert!(stamp::verify(&spare, seal, None));
    }

    #[test]
    fn another_write_after_scan_invalidates_a_partial_patch() {
        let temp = tempfile::tempdir().unwrap();
        let src = temp.path().join("source");
        let spare = temp.path().join("spare");
        fs::create_dir(&src).unwrap();
        fs::write(src.join("file"), "old").unwrap();
        let old = stamp::source(&src, None, 0).unwrap();
        clone_entry(&src, &spare).unwrap();
        fs::write(src.join("file"), "new").unwrap();
        let new = stamp::recheck(&src, &old, None).unwrap();
        fs::write(src.join("late"), "latest").unwrap();
        assert!(repair(&src, &spare, &old, &new).is_err());
        assert_eq!(fs::read(src.join("late")).unwrap(), b"latest");
        assert_eq!(fs::read(src.join("file")).unwrap(), b"new");
    }

    #[test]
    fn refuses_redirected_parent_and_oversized_index() {
        let temp = tempfile::tempdir().unwrap();
        let src = temp.path().join("source");
        let spare = temp.path().join("spare");
        let external = temp.path().join("outside");
        fs::create_dir_all(src.join("dir")).unwrap();
        fs::write(src.join("dir/file"), "original").unwrap();
        let old = stamp::source(&src, None, 0).unwrap();
        clone_entry(&src, &spare).unwrap();
        fs::write(src.join("dir/file"), "updated").unwrap();
        let new = stamp::source(&src, None, 0).unwrap();
        fs::rename(spare.join("dir"), &external).unwrap();
        symlink(&external, spare.join("dir")).unwrap();
        assert!(repair(&src, &spare, &old, &new).is_err());
        assert_eq!(fs::read(external.join("file")).unwrap(), b"original");
        let mut index = Index::new(&src.metadata().unwrap());
        assert!(index.reserve(MAX_INDEX_BYTES));
        index.merge(Some(Index::new(&src.metadata().unwrap())));
        assert!(!index.reserve(1));
        assert!(!index.complete());
    }
}
