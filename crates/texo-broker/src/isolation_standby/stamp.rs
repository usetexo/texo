//! Batch-read APFS file identities, write generations and metadata. Never follow
//! links. An unavailable/zero generation (including a writable mapping) makes
//! this subtree ineligible for reuse.
use super::delta::{Index, Member};
use std::ffi::CStr;
use std::fs::{File, OpenOptions};
use std::io::{self, ErrorKind};
use std::os::fd::{AsRawFd, FromRawFd};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, mpsc};

use sha2::{Digest, Sha256};

const MASK: u32 = libc::ATTR_CMN_RETURNED_ATTRS
    | libc::ATTR_CMN_NAME
    | libc::ATTR_CMN_DEVID
    | libc::ATTR_CMN_OBJTYPE
    | libc::ATTR_CMN_CRTIME
    | libc::ATTR_CMN_MODTIME
    | libc::ATTR_CMN_CHGTIME
    | libc::ATTR_CMN_OWNERID
    | libc::ATTR_CMN_GRPID
    | libc::ATTR_CMN_ACCESSMASK
    | libc::ATTR_CMN_FLAGS
    | libc::ATTR_CMN_GEN_COUNT
    | libc::ATTR_CMN_FILEID;

// Darwin packs the attribute record on four-byte boundaries in bitmap order.
#[repr(C, packed(4))]
#[derive(Clone, Copy)]
struct Entry {
    length: u32,
    returned: libc::attribute_set_t,
    name: libc::attrreference_t,
    device: i32,
    kind: u32,
    birth: libc::timespec,
    modified: libc::timespec,
    changed: libc::timespec,
    uid: u32,
    gid: u32,
    mode: u32,
    flags: u32,
    generation: u32,
    inode: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Stamp {
    digest: [u8; 32],
    pub(super) entries: usize,
    directories: usize,
}

pub(super) fn stamp(path: &Path) -> io::Result<Stamp> {
    compute(path, None, 0)
}

#[derive(Clone)]
pub(super) struct Source {
    pub(super) stamp: Stamp,
    pub(super) index: Option<Arc<Index>>,
}

pub(super) fn source(
    path: &Path,
    claimed: Option<&AtomicBool>,
    helpers: usize,
) -> io::Result<Source> {
    scan(path, claimed, helpers, true, None)
}

// Leave small trees on the existing worker. Only foreground revalidation
// uses helpers, never speculative scans or continuous background refresh.
impl Stamp {
    pub(super) fn helpers(&self) -> usize {
        // A flat directory cannot be split across readers. Keep the old
        // fan-out when bulk enumeration already covers the tree cheaply.
        (self.entries / (32 * 1024))
            .min(self.directories / 256)
            .min(2)
    }
}

pub(super) fn verify(path: &Path, expected: Stamp, claimed: Option<&AtomicBool>) -> bool {
    let helpers = if claimed.is_some() {
        0
    } else {
        expected.helpers()
    };
    compute(path, claimed, helpers).is_ok_and(|value| value == expected)
}

fn compute(path: &Path, claimed: Option<&AtomicBool>, helpers: usize) -> io::Result<Stamp> {
    Ok(scan(path, claimed, helpers, false, None)?.stamp)
}

pub(super) fn recheck(
    path: &Path,
    before: &Source,
    claimed: Option<&AtomicBool>,
) -> io::Result<Source> {
    let helpers = if claimed.is_some() {
        0
    } else {
        before.stamp.helpers()
    };
    scan(
        path,
        claimed,
        helpers,
        before.index.is_some(),
        before.index.clone(),
    )
}

fn scan(
    path: &Path,
    claimed: Option<&AtomicBool>,
    helpers: usize,
    indexed: bool,
    baseline: Option<Arc<Index>>,
) -> io::Result<Source> {
    let dir = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(path)?;
    let meta = dir.metadata()?;
    let mut hash = Sha256::new();
    for n in [
        meta.dev() as u64,
        meta.ino(),
        meta.mode() as u64,
        meta.uid() as u64,
        meta.gid() as u64,
        meta.ctime() as u64,
        meta.ctime_nsec() as u64,
        meta.mtime() as u64,
        meta.mtime_nsec() as u64,
    ] {
        hash.update(n.to_ne_bytes());
    }
    let device = meta.dev() as i32;
    let new_scan = || Scan {
        index: indexed.then(|| Index::new(&meta)),
        baseline: baseline.clone(),
        ..Scan::default()
    };
    let mut tree = new_scan();
    if helpers == 0 {
        tree.visit(&dir, device, meta.ino(), 0, claimed, None)?;
    } else {
        // A zero-capacity channel hands off an already opened directory only
        // to an idle helper. No backlog of open descriptors, no path reopens.
        let (tx, rx) = mpsc::sync_channel::<Job>(0);
        let rx = Mutex::new(rx);
        std::thread::scope(|scope| -> io::Result<()> {
            let mut handles = Vec::new();
            for _ in 0..helpers {
                let helper =
                    std::thread::Builder::new().spawn_scoped(scope, || -> io::Result<Scan> {
                        let mut local = new_scan();
                        loop {
                            let next = rx.lock().unwrap().recv();
                            let Ok(job) = next else { return Ok(local) };
                            local.visit(
                                &job.dir,
                                device,
                                job.ino,
                                job.depth,
                                claimed,
                                Some(&job.sender),
                            )?;
                        }
                    });
                match helper {
                    Ok(h) => handles.push(h),
                    Err(_) => break,
                }
            }
            let result = tree.visit(&dir, device, meta.ino(), 0, claimed, Some(&tx));
            drop(tx);
            result?;
            for h in handles {
                let other = h.join().map_err(|_| ErrorKind::Other)??;
                tree.entries += other.entries;
                tree.dirs.extend(other.dirs);
                if let Some(index) = &mut tree.index {
                    index.merge(other.index);
                }
            }
            Ok(())
        })?;
    }
    // Each parent record contains the child's name and inode. Bind every
    // directory digest to that same inode, independent of scheduling order.
    let directories = tree.dirs.len();
    tree.dirs.sort_unstable();
    for (ino, digest) in tree.dirs {
        hash.update(ino.to_ne_bytes());
        hash.update(digest);
    }
    Ok(Source {
        stamp: Stamp {
            digest: hash.finalize().into(),
            entries: tree.entries,
            directories,
        },
        index: tree.index.filter(Index::complete).map(Arc::new),
    })
}

struct Job {
    dir: File,
    ino: u64,
    depth: usize,
    sender: mpsc::SyncSender<Job>,
}
#[derive(Default)]
struct Scan {
    baseline: Option<Arc<Index>>,
    index: Option<Index>,
    shallow: bool,
    entries: usize,
    dirs: Vec<(u64, [u8; 32])>,
    buffers: Vec<Vec<u8>>,
}

impl Scan {
    fn visit(
        &mut self,
        dir: &File,
        device: i32,
        ino: u64,
        depth: usize,
        claimed: Option<&AtomicBool>,
        tx: Option<&mpsc::SyncSender<Job>>,
    ) -> io::Result<()> {
        let mut hash = Sha256::new();
        let mut members = Vec::new();
        if depth > 128 {
            return Err(ErrorKind::Unsupported.into());
        }
        let mut attrs = libc::attrlist {
            bitmapcount: libc::ATTR_BIT_MAP_COUNT,
            reserved: 0,
            commonattr: MASK,
            volattr: 0,
            dirattr: 0,
            fileattr: 0,
            forkattr: 0,
        };
        // Reuse one bulk buffer per recursion level as we traverse sibling trees.
        let mut buf = self.buffers.pop().unwrap_or_else(|| vec![0u8; 32 * 1024]);
        loop {
            if claimed.is_some_and(|flag| flag.load(Ordering::Relaxed)) {
                return Err(ErrorKind::Interrupted.into());
            }
            // SAFETY: both buffers are valid for the lengths passed; packed fields
            // and relative names are bounds-checked below before they are read.
            let count = unsafe {
                libc::getattrlistbulk(
                    dir.as_raw_fd(),
                    (&raw mut attrs).cast(),
                    buf.as_mut_ptr().cast(),
                    buf.len(),
                    (libc::FSOPT_ATTR_CMN_EXTENDED | libc::FSOPT_PACK_INVAL_ATTRS) as u64,
                )
            };
            if count < 0 {
                return Err(io::Error::last_os_error());
            }
            if count == 0 {
                break;
            }
            self.entries += count as usize;
            let mut rest = &buf[..];
            for _ in 0..count {
                if rest.len() < size_of::<Entry>() {
                    return Err(ErrorKind::InvalidData.into());
                }
                let entry = unsafe { rest.as_ptr().cast::<Entry>().read_unaligned() };
                let len = entry.length as usize;
                if len < size_of::<Entry>() || len > rest.len() {
                    return Err(ErrorKind::InvalidData.into());
                }
                let (record, next) = rest.split_at(len);
                rest = next;
                if entry.returned.commonattr != MASK
                    || entry.generation == 0
                    || entry.device != device
                    || !matches!(entry.kind, 1 | 2 | 5)
                {
                    return Err(ErrorKind::Unsupported.into());
                }
                let offset = std::mem::offset_of!(Entry, name)
                    .checked_add_signed(entry.name.attr_dataoffset as isize)
                    .ok_or(ErrorKind::InvalidData)?;
                let name = record
                    .get(offset..)
                    .and_then(|tail| tail.get(..entry.name.attr_length as usize))
                    .and_then(|bytes| CStr::from_bytes_with_nul(bytes).ok())
                    .ok_or(ErrorKind::InvalidData)?;
                if matches!(name.to_bytes(), b"" | b"." | b"..") || name.to_bytes().contains(&b'/')
                {
                    return Err(ErrorKind::InvalidData.into());
                }
                hash.update(entry.name.attr_length.to_ne_bytes());
                hash.update(name.to_bytes());
                let identity = &record[std::mem::offset_of!(Entry, device)..size_of::<Entry>()];
                hash.update(identity);
                if self.baseline.is_none()
                    && let Some(index) = &mut self.index
                    && index.reserve(Member::estimated_bytes(name))
                {
                    members.push(Member {
                        name: name.to_owned(),
                        directory: (entry.kind == 2).then_some(entry.inode),
                        fingerprint: Sha256::digest(identity).into(),
                    });
                }
                if entry.kind == 2 && !self.shallow {
                    let fd = unsafe {
                        libc::openat(
                            dir.as_raw_fd(),
                            name.as_ptr(),
                            libc::O_RDONLY | libc::O_CLOEXEC | libc::O_NOFOLLOW | libc::O_DIRECTORY,
                        )
                    };
                    if fd < 0 {
                        return Err(io::Error::last_os_error());
                    }
                    let child = unsafe { File::from_raw_fd(fd) };
                    if child.metadata()?.ino() != entry.inode {
                        return Err(ErrorKind::InvalidData.into());
                    }
                    let child = if let Some(sender) = tx {
                        match sender.try_send(Job {
                            dir: child,
                            ino: entry.inode,
                            depth: depth + 1,
                            sender: sender.clone(),
                        }) {
                            Ok(()) => continue,
                            Err(
                                mpsc::TrySendError::Full(j) | mpsc::TrySendError::Disconnected(j),
                            ) => j.dir,
                        }
                    } else {
                        child
                    };
                    self.visit(&child, device, entry.inode, depth + 1, claimed, tx)?;
                }
            }
        }
        self.buffers.push(buf);
        let digest = hash.finalize().into();
        self.dirs.push((ino, digest));
        if let Some(index) = &mut self.index {
            if let Some(old) = &self.baseline {
                // The full hash still covers every entry. Allocate names and
                // fingerprints only for listings that failed that comparison.
                if !index.reuse(old, ino, digest) {
                    let fresh = rustix::fs::openat(
                        dir,
                        c".",
                        rustix::fs::OFlags::RDONLY
                            | rustix::fs::OFlags::DIRECTORY
                            | rustix::fs::OFlags::CLOEXEC,
                        rustix::fs::Mode::empty(),
                    )?;
                    let mut direct = Scan {
                        shallow: true,
                        index: Some(Index::new(&dir.metadata()?)),
                        ..Scan::default()
                    };
                    direct.visit(&fresh.into(), device, ino, 0, claimed, None)?;
                    if direct.dirs[0].1 != digest {
                        return Err(ErrorKind::InvalidData.into());
                    }
                    index.merge(direct.index);
                }
            } else {
                index.insert(ino, digest, members);
            }
        }
        Ok(())
    }
}

// Re-read only the direct entries of a directory touched by a repair.
pub(super) fn listing(dir: &File) -> io::Result<[u8; 32]> {
    let meta = dir.metadata()?;
    let mut scan = Scan {
        shallow: true,
        ..Scan::default()
    };
    scan.visit(dir, meta.dev() as i32, meta.ino(), 0, None, None)?;
    Ok(scan.dirs[0].1)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn flat_and_small_trees_stay_serial_and_helpers_are_bounded() {
        let count = |entries, directories| {
            Stamp {
                digest: [0; 32],
                entries,
                directories,
            }
            .helpers()
        };
        assert_eq!(count(120_000, 5), 0);
        assert_eq!(count(2_000, 600), 0);
        assert_eq!(count(35_000, 600), 1);
        assert_eq!(count(350_000, 5_000), 2);
    }

    #[test]
    fn parallel_walk_matches_serial_and_catches_deep_mutations() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("tree");
        for i in 0..48 {
            let path = root.join(format!("{i}/a/b"));
            fs::create_dir_all(&path).unwrap();
            fs::write(path.join("x"), "123").unwrap();
        }
        std::os::unix::fs::symlink("../other", root.join("link")).unwrap();
        let initial = stamp(&root).unwrap();
        assert_eq!(initial.entries, 48 * 4 + 1);
        for helpers in [1, 2, 3, 1] {
            assert_eq!(compute(&root, None, helpers).unwrap(), initial);
        }
        fs::write(root.join("15/a/b/x"), "456").unwrap();
        let edited = compute(&root, None, 2).unwrap();
        assert_ne!(initial, edited);
        assert_eq!(stamp(&root).unwrap(), edited);
        fs::rename(root.join("17/a/b"), root.join("18/a/c")).unwrap();
        let renamed = compute(&root, None, 2).unwrap();
        assert_ne!(edited, renamed);
        assert_eq!(stamp(&root).unwrap(), renamed);
        let canceled = AtomicBool::new(true);
        assert_eq!(
            compute(&root, Some(&canceled), 2).unwrap_err().kind(),
            ErrorKind::Interrupted
        );
    }

    #[test]
    fn error_in_a_subtree_invalidates_the_entire_stamp() {
        let tmp = tempfile::tempdir().unwrap();
        let mut path = tmp.path().to_owned();
        for _ in 0..130 {
            path.push("d");
        }
        fs::create_dir_all(&path).unwrap();
        assert_eq!(
            compute(tmp.path(), None, 2).unwrap_err().kind(),
            ErrorKind::Unsupported
        );
    }
}
