//! FSEvents is only a hint to prepare work ahead of time. Neither an empty
//! event queue nor a successful refresh authorizes handing out a directory.
use super::*;
use notify::{RecursiveMode, Watcher};
use std::collections::BTreeMap;
use std::time::Instant;

#[derive(Default)]
struct Dirty {
    names: BTreeMap<OsString, Instant>,
    lost: bool,
}

impl Dirty {
    fn record(&mut self, source: &Path, event: notify::Result<notify::Event>) {
        let Ok(event) = event else {
            self.lost = true;
            return;
        };
        if event.need_rescan() || event.paths.is_empty() {
            self.lost = true;
            return;
        }
        for path in event.paths {
            let Some(std::path::Component::Normal(name)) = path
                .strip_prefix(source)
                .ok()
                .and_then(|r| r.components().next())
            else {
                self.lost = true;
                return;
            };
            if super::super::COW_SKIP_TOP_LEVEL
                .iter()
                .any(|skip| name == *skip)
                || name
                    .as_bytes()
                    .starts_with(super::super::DELETING_PREFIX.as_bytes())
            {
                continue;
            }
            if self.names.len() >= 256 {
                self.lost = true;
                return;
            }
            self.names.insert(name.to_owned(), Instant::now());
        }
    }
}

pub(super) struct Changes {
    pending: Arc<Mutex<Dirty>>,
    rx: mpsc::Receiver<()>,
    _watch: Option<notify::RecommendedWatcher>,
}

impl Changes {
    pub(super) fn new(source: &Path) -> (Self, mpsc::SyncSender<()>) {
        let (tx, rx) = mpsc::sync_channel(1);
        let pending = Arc::new(Mutex::new(Dirty::default()));
        let state = pending.clone();
        let root = source.to_owned();
        let wake = tx.clone();
        let watch = notify::recommended_watcher(move |event| {
            let mut dirty = state.lock().unwrap();
            if dirty.lost {
                return;
            }
            let was_empty = dirty.names.is_empty();
            dirty.record(&root, event);
            if dirty.lost || (was_empty && !dirty.names.is_empty()) {
                let _ = wake.try_send(());
            }
        })
        .and_then(|mut w| {
            w.watch(source, RecursiveMode::Recursive)?;
            Ok(w)
        });
        // Watch setup can fail. The foreground independently rechecks both
        // trees, so the old verified standby path is still safe in that case.
        (
            Self {
                pending,
                rx,
                _watch: watch.ok(),
            },
            tx,
        )
    }

    pub(super) fn maintain(
        &self,
        slot: &Slot,
        data: &Path,
        source: &Path,
        scratch: &Path,
        entries: &Preparation,
        ttl: Duration,
    ) {
        let started = Instant::now();
        let mut last_refresh = None::<Instant>;
        loop {
            let age = started
                .max(slot.worker.lock().unwrap().last_hint.unwrap_or(started))
                .elapsed();
            let remaining = slot.retention(ttl).saturating_sub(age);
            if remaining.is_zero()
                || entries.claimed.load(Ordering::Acquire)
                || slot.rank.load(Ordering::Relaxed) >= pool::budget(data)
            {
                break;
            }
            let pending = self.pending.lock().unwrap();
            if pending.lost {
                break;
            }
            let delay = if pending.names.is_empty() {
                // No scans on quiet workspaces. Revisit only the free-space budget.
                Duration::from_secs(60)
            } else {
                Duration::from_millis(350).max(last_refresh.map_or(Duration::ZERO, |last| {
                    Duration::from_secs(2).saturating_sub(last.elapsed())
                }))
            };
            let dirty = !pending.names.is_empty();
            drop(pending);
            if !dirty {
                let _ = self.rx.recv_timeout(remaining.min(delay));
                continue;
            }
            // Bound work during bursts. Coalesce writes before starting I/O.
            std::thread::sleep(delay.min(remaining));
            if delay >= remaining {
                continue;
            }
            let batch = {
                let mut pending = self.pending.lock().unwrap();
                if pending.lost {
                    break;
                }
                // Leave active writers queued instead of cloning a busy tree
                // repeatedly. Checkout can still use the normal cold path.
                pending
                    .names
                    .extract_if(.., |_, last| last.elapsed() >= Duration::from_millis(300))
                    .map(|(name, _)| name)
                    .collect::<Vec<_>>()
            };
            if batch.is_empty() {
                continue;
            }
            last_refresh = Some(Instant::now());
            for name in batch {
                if entries.claimed.load(Ordering::Acquire) {
                    return;
                }
                if !entries.proofs.lock().unwrap().trees.contains_key(&name) {
                    continue;
                }
                if slot.rank.load(Ordering::Relaxed) >= pool::budget(data) {
                    return;
                }
                if let Err(err) = refresh(source, scratch, &name, entries) {
                    tracing::debug!("Standby refresh skipped: {err}");
                }
            }
        }
    }
}

fn refresh(source: &Path, scratch: &Path, name: &OsString, entries: &Preparation) -> Result<()> {
    let src = source.join(name);
    let dst = scratch.join(name);
    let Some((old, previous)) = entries.proofs.lock().unwrap().trees.get(name).cloned() else {
        return Ok(());
    };
    let before = stamp::recheck(&src, &old, Some(&entries.claimed))?;
    if old.stamp == before.stamp {
        return Ok(());
    }
    if old.index.is_some()
        && before.index.is_some()
        && previous
            .get()
            .copied()
            .flatten()
            .is_some_and(|v| stamp::verify(&dst, v, Some(&entries.claimed)))
    {
        // Publish an empty seal under the same lock as checkout. A racing
        // reader waits for completion and never observes a partial repair.
        let seal = Seal::default();
        {
            let mut proofs = entries.proofs.lock().unwrap();
            if entries.claimed.load(Ordering::Acquire) {
                return Ok(());
            }
            proofs.insert(name.clone(), (before.clone(), seal.clone()));
        }
        let sealed = delta::repair(&src, &dst, &old, &before)
            .ok()
            .and_then(|()| stamp(&dst).ok());
        let _ = seal.set(sealed);
        if sealed.is_some() {
            return Ok(());
        }
    }
    // Failed or unsupported repairs fall back to a fresh top-level clone.
    let staging = scratch.parent().unwrap().join("refresh");
    if entries.claimed.load(Ordering::Acquire) {
        return Ok(());
    }
    let outcome = (|| -> Result<()> {
        clone_entry(&src, &staging)?;
        let seal = Seal::default();
        {
            let mut proofs = entries.proofs.lock().unwrap();
            if entries.claimed.load(Ordering::Acquire) {
                return Ok(());
            }
            rustix::fs::renameat_with(
                rustix::fs::CWD,
                &staging,
                rustix::fs::CWD,
                &dst,
                rustix::fs::RenameFlags::EXCHANGE,
            )?;
            proofs.insert(name.clone(), (before, seal.clone()));
        }
        // Exchange changes ctime. Seal the installed tree and wake any racing
        // checkout even when validation fails.
        let _ = seal.set(stamp(&dst).ok());
        Ok(())
    })();
    safe_delete_path(&staging, None, None)?;
    outcome
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn events_are_bounded_and_rescan_or_root_change_invalidates() {
        let root = Path::new("/src");
        let mut dirty = Dirty::default();
        dirty.record(
            root,
            Ok(notify::Event::default().add_path(root.join("node_modules/x"))),
        );
        assert!(dirty.names.is_empty());
        for i in 0..500 {
            dirty.record(
                root,
                Ok(notify::Event::default().add_path(root.join(format!("a/{i}")))),
            );
        }
        assert_eq!(dirty.names.len(), 1);
        assert!(!dirty.lost);
        dirty.record(
            root,
            Ok(notify::Event::default().set_flag(notify::event::Flag::Rescan)),
        );
        assert!(dirty.lost);
        let mut dirty = Dirty::default();
        dirty.record(root, Ok(notify::Event::default().add_path(root.to_owned())));
        assert!(dirty.lost);
    }
}
