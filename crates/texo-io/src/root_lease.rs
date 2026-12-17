//! A lease on a physical root. Kernel rename/delete events latch revocation even
//! when an A-B-A path swap completes between two reads. This owns no business data.
use std::{
    fs::File,
    io,
    os::{fd::AsRawFd, unix::fs::MetadataExt},
    path::{Path, PathBuf},
    sync::{
        Mutex,
        atomic::{AtomicBool, Ordering},
    },
};
pub struct RootLease {
    path: PathBuf,
    directory: File,
    revoked: AtomicBool,
    events: Mutex<Events>,
}
#[cfg(target_os = "macos")]
struct Events(kqueue::Watcher);
#[cfg(target_os = "linux")]
struct Events(std::os::fd::OwnedFd);
#[cfg(not(any(target_os = "linux", target_os = "macos")))]
struct Events;
impl RootLease {
    pub fn capture(path: &Path) -> io::Result<Self> {
        let directory = File::open(path)?;
        #[cfg(target_os = "macos")]
        let events = {
            use kqueue::{EventFilter, FilterFlag};
            let mut queue = kqueue::Watcher::new()?;
            queue.add_fd(
                directory.as_raw_fd(),
                EventFilter::EVFILT_VNODE,
                FilterFlag::NOTE_RENAME | FilterFlag::NOTE_DELETE | FilterFlag::NOTE_REVOKE,
            )?;
            queue.watch()?;
            Events(queue)
        };
        #[cfg(target_os = "linux")]
        let events = {
            use std::{
                ffi::CString,
                os::{
                    fd::{FromRawFd, OwnedFd},
                },
            };
            // /proc/self/fd resolves the already opened directory, not a second
            // lookup of the replaceable business path.
            let target =
                CString::new(format!("/proc/self/fd/{}", directory.as_raw_fd()).as_bytes())
                    .unwrap();
            let fd = unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) };
            if fd < 0 {
                return Err(io::Error::last_os_error());
            }
            let fd = unsafe { OwnedFd::from_raw_fd(fd) };
            if unsafe {
                libc::inotify_add_watch(
                    fd.as_raw_fd(),
                    target.as_ptr(),
                    libc::IN_MOVE_SELF | libc::IN_DELETE_SELF | libc::IN_UNMOUNT,
                )
            } < 0
            {
                return Err(io::Error::last_os_error());
            }
            Events(fd)
        };
        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        let events = return Err(io::Error::new(
            io::ErrorKind::Unsupported,
            "atomic runtime root lease unavailable",
        ));
        let value = Self {
            path: path.to_path_buf(),
            directory,
            revoked: AtomicBool::new(false),
            events: Mutex::new(events),
        };
        value.check()?;
        Ok(value)
    }
    pub fn check(&self) -> io::Result<()> {
        if self.revoked.load(Ordering::Acquire) {
            return Err(io::Error::other("original runtime root retired"));
        }
        let event = self
            .events
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .changed();
        let result = (|| {
            if event? {
                return Err(io::Error::other("original runtime root renamed or revoked"));
            }
            let now = std::fs::metadata(&self.path)?;
            let before = self.directory.metadata()?;
            if now.dev() != before.dev() || now.ino() != before.ino() {
                return Err(io::Error::other("original runtime root replaced"));
            }
            Ok(())
        })();
        if result.is_err() {
            self.revoked.store(true, Ordering::Release);
        }
        result
    }
}
impl Events {
    fn changed(&mut self) -> io::Result<bool> {
        #[cfg(target_os = "macos")]
        {
            loop {
                match self.0.poll(None) {
                    None => return Ok(false),
                    // kqueue reports an interrupted kevent as an Error event.
                    // No directory notification was observed; retry the same
                    // watch without revoking its original physical-root lease.
                    Some(kqueue::Event {
                        data: kqueue::EventData::Error(error),
                        ..
                    }) if error.kind() == io::ErrorKind::Interrupted => continue,
                    Some(kqueue::Event {
                        data: kqueue::EventData::Error(error),
                        ..
                    }) => return Err(error),
                    Some(_) => return Ok(true),
                }
            }
        }
        #[cfg(target_os = "linux")]
        {
            let mut bytes = [0u8; 4096];
            let n =
                unsafe { libc::read(self.0.as_raw_fd(), bytes.as_mut_ptr().cast(), bytes.len()) };
            if n >= 0 {
                return Ok(n > 0);
            }
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::WouldBlock {
                Ok(false)
            } else {
                Err(error)
            }
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        {
            Err(io::Error::other("runtime root watch unavailable"))
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(target_os = "macos")]
    #[test]
    fn signals_preserve_the_root_watch_without_weakening_aba_revocation() {
        const CHILD: &str = "TEXO_ROOT_LEASE_SIGNAL_TEST_CHILD";
        if std::env::var_os(CHILD).is_none() {
            // Signal dispositions are process-wide. Keep this kernel-level
            // regression isolated from the other concurrently running tests.
            let output = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "root_lease::tests::signals_preserve_the_root_watch_without_weakening_aba_revocation", "--nocapture"])
                .env(CHILD, "1")
                .output().unwrap();
            assert!(
                output.status.success(),
                "{}{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            return;
        }
        extern "C" fn handle_signal(_: libc::c_int) {}
        unsafe {
            let mut action: libc::sigaction = std::mem::zeroed();
            action.sa_sigaction = handle_signal as *const () as usize;
            libc::sigemptyset(&mut action.sa_mask);
            assert_eq!(
                libc::sigaction(libc::SIGUSR1, &action, std::ptr::null_mut()),
                0
            );
        }
        let root = std::env::temp_dir().join(format!(
            "texo-root-lease-signal-{}",
            texo_proto::creation::Intent::new(None, None).request_id
        ));
        std::fs::create_dir(&root).unwrap();
        let lease = RootLease::capture(&root).unwrap();
        let thread = unsafe { libc::pthread_self() };
        let done = std::sync::Arc::new(AtomicBool::new(false));
        let finished = done.clone();
        let sender = std::thread::spawn(move || {
            while !finished.load(Ordering::Relaxed) {
                unsafe {
                    libc::pthread_kill(thread, libc::SIGUSR1);
                }
                std::thread::sleep(std::time::Duration::from_micros(30));
            }
        });
        let result = (0..100_000).try_for_each(|_| lease.check());
        done.store(true, Ordering::Relaxed);
        sender.join().unwrap();
        // A real rename-and-restore still retires the very same watch.
        let old = root.with_extension("old");
        std::fs::rename(&root, &old).unwrap();
        std::fs::create_dir(&root).unwrap();
        std::fs::remove_dir(&root).unwrap();
        std::fs::rename(&old, &root).unwrap();
        let revoked = lease.check().is_err();
        std::fs::remove_dir_all(root).unwrap();
        result.unwrap();
        assert!(revoked);
    }
    #[test]
    fn unobserved_aba_retires_but_normal_children_do_not() {
        let root = std::env::temp_dir().join(format!(
            "texo-root-lease-{}",
            texo_proto::creation::Intent::new(None, None).request_id
        ));
        std::fs::create_dir(&root).unwrap();
        let old = root.with_extension("old");
        let lease = RootLease::capture(&root).unwrap();
        std::fs::write(root.join("normal-save"), "a").unwrap();
        lease.check().unwrap();
        std::fs::rename(&root, &old).unwrap();
        std::fs::create_dir(&root).unwrap();
        std::fs::remove_dir(&root).unwrap();
        std::fs::rename(&old, &root).unwrap();
        assert!(lease.check().is_err());
        assert!(lease.check().is_err());
        std::fs::remove_dir_all(root).unwrap();
    }
}
