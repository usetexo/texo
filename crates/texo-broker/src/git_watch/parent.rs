//! True directory-only watches. FSEvents' NonRecursive still subscribes to the
//! entire subtree in the daemon, so it must not watch a repository's parent.
use std::collections::HashMap;
use std::io;
use std::os::fd::{AsRawFd, RawFd};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use anyhow::Result;
use kqueue::{EventFilter, FilterFlag, Ident};
use tokio::io::unix::AsyncFd;

use super::Changes;

struct Queue(Arc<Mutex<kqueue::Watcher>>);

impl AsRawFd for Queue {
    fn as_raw_fd(&self) -> RawFd {
        self.0.lock().unwrap_or_else(|e| e.into_inner()).as_raw_fd()
    }
}

pub(super) struct ParentWatch {
    queue: Arc<Mutex<kqueue::Watcher>>,
    watched: HashMap<PathBuf, (u64, u64)>,
    worker: tokio::task::JoinHandle<()>,
}

impl Drop for ParentWatch {
    fn drop(&mut self) {
        self.worker.abort();
    }
}

impl ParentWatch {
    pub(super) fn new(changes: Arc<Changes>) -> Result<Self> {
        let queue = Arc::new(Mutex::new(kqueue::Watcher::new()?));
        let reader = AsyncFd::with_interest(Queue(queue.clone()), tokio::io::Interest::READABLE)?;
        let worker = tokio::spawn(async move {
            loop {
                let Ok(mut ready) = reader.readable().await else {
                    break;
                };
                let event = ready.try_io(|inner| {
                    inner
                        .get_ref()
                        .0
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .poll(None)
                        .ok_or_else(|| io::Error::from(io::ErrorKind::WouldBlock))
                });
                match event {
                    Ok(Ok(event)) => {
                        if let Ident::Filename(_, path) = event.ident {
                            changes.parent_changed(std::path::Path::new(&path));
                        }
                    }
                    Ok(Err(_)) => break,
                    Err(_) => {}
                }
            }
        });
        Ok(Self {
            queue,
            watched: HashMap::new(),
            worker,
        })
    }

    pub(super) fn update(&mut self, desired: HashMap<PathBuf, (u64, u64)>) -> Result<()> {
        let mut queue = self.queue.lock().unwrap_or_else(|e| e.into_inner());
        for (path, identity) in &desired {
            if self.watched.get(path) == Some(identity) {
                continue;
            }
            queue.add_filename(
                path,
                EventFilter::EVFILT_VNODE,
                FilterFlag::NOTE_WRITE
                    | FilterFlag::NOTE_RENAME
                    | FilterFlag::NOTE_DELETE
                    | FilterFlag::NOTE_REVOKE,
            )?;
            queue.watch()?;
            self.watched.insert(path.clone(), *identity);
        }
        self.watched.retain(|path, _| {
            if desired.contains_key(path) {
                return true;
            }
            let _ = queue.remove_filename(path, EventFilter::EVFILT_VNODE);
            false
        });
        Ok(())
    }
}
