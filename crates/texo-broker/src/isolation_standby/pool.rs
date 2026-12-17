//! Each slot has its own private lock and one worker. Never start an extra
//! worker to get around a slot being reclaimed or an in-flight checkout.
use super::{Arc, Mutex, Path, PathBuf, Ready, Slot, Worker};
use std::sync::atomic::Ordering;
use std::time::Duration;

const GIB: u64 = 1024 * 1024 * 1024;
const CACHES: [&str; 2] = ["isolation-standby", "isolation-standby-2"];

fn capacity(bytes: u64) -> usize {
    if bytes < 2 * GIB {
        0
    } else if bytes < 12 * GIB {
        1
    } else {
        2
    }
}

pub(super) fn budget(data: &Path) -> usize {
    rustix::fs::statvfs(data).map_or(0, |s| capacity(s.f_bavail.saturating_mul(s.f_frsize)))
}

#[derive(Default)]
pub(crate) struct Pool {
    // Most recently requested first.
    slots: Mutex<Vec<Arc<Slot>>>,
}

impl Pool {
    pub(crate) fn recover(data: PathBuf) {
        for name in CACHES {
            Slot::recover(data.join(name));
        }
    }

    pub(in super::super) fn take(&self, source: &Path) -> Option<Ready> {
        let mut slots = self.slots.lock().ok()?;
        for index in 0..slots.len() {
            if let Some(ready) = slots[index].take(source) {
                promote(&mut slots, index);
                return Some(ready);
            }
        }
        None
    }

    pub(crate) fn warm(&self, data: PathBuf, source: PathBuf) {
        self.schedule(data, source, false);
    }

    pub(in super::super) fn refill(&self, data: PathBuf, source: PathBuf) {
        self.schedule(data, source, true);
    }

    fn schedule(&self, data: PathBuf, source: PathBuf, refill: bool) {
        let limit = budget(&data);
        self.schedule_with_limit(data, source, refill, limit);
    }

    fn schedule_with_limit(&self, data: PathBuf, source: PathBuf, refill: bool, limit: usize) {
        let mut slots = self.slots.lock().unwrap();
        if slots.is_empty() {
            slots.extend((0..CACHES.len()).map(|index| {
                Arc::new(Slot {
                    index,
                    ..Default::default()
                })
            }));
        }
        for slot in &slots[limit..] {
            slot.retire();
        }
        if limit == 0 {
            return;
        }
        let slots = &mut slots[..limit];
        let matches = |w: &Worker| w.next.as_ref().or(w.source.as_ref()) == Some(&source);
        let index = slots
            .iter()
            .position(|s| matches(&s.worker.lock().unwrap()))
            .or_else(|| {
                slots
                    .iter()
                    .position(|s| s.worker.lock().unwrap().source.is_none())
            });
        // A speculative refill never evicts another active workspace.
        if index.is_none() && refill {
            return;
        }
        let index = index.unwrap_or(limit - 1);
        promote(slots, index);
        slots[0].start(data, source, refill);
    }
}

fn promote(slots: &mut [Arc<Slot>], index: usize) {
    slots[..=index].rotate_right(1);
    for (rank, slot) in slots.iter().enumerate() {
        slot.rank.store(rank, Ordering::Relaxed);
    }
}

impl Drop for Pool {
    fn drop(&mut self) {
        for slot in self.slots.get_mut().unwrap() {
            slot.retire();
        }
    }
}

impl Slot {
    pub(super) fn cache(&self, data: &Path) -> PathBuf {
        data.join(CACHES[self.index])
    }
    fn retire(&self) {
        let mut w = self.worker.lock().unwrap();
        w.next = None;
        w.retiring = true;
        if let Some(ready) = w.ready.take() {
            ready.entries.claimed.store(true, Ordering::Release);
        }
        self.wake.notify_one();
    }
    pub(super) fn retention(&self, default: Duration) -> Duration {
        let w = self.worker.lock().unwrap();
        if w.retiring || w.next.is_some() {
            return Duration::ZERO;
        }
        // Frequent visits renew the lease and keep the spare longer.
        default * (1 + u32::from(w.revisits.min(2)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn recent_hot_workspace_survives_pressure_and_refill_does_not_evict() {
        // Populate worker identities without starting background I/O.
        let pool = Pool::default();
        let slots: Vec<_> = ["a", "b"]
            .into_iter()
            .enumerate()
            .map(|(index, name)| {
                let slot = Arc::new(Slot {
                    index,
                    ..Slot::default()
                });
                slot.worker.lock().unwrap().source = Some(name.into());
                slot
            })
            .collect();
        *pool.slots.lock().unwrap() = slots.clone();
        let hint = |name: &str, refill, limit| {
            pool.schedule_with_limit(PathBuf::new(), name.into(), refill, limit)
        };
        hint("b", false, 2);
        hint("b", false, 2);
        assert_eq!(slots[1].rank.load(Ordering::Relaxed), 0);
        assert_eq!(slots[1].retention(super::super::TTL), super::super::TTL * 3);
        hint("other", true, 2);
        assert!(
            slots
                .iter()
                .all(|s| s.worker.lock().unwrap().next.is_none())
        );
        hint("b", false, 1);
        assert!(slots[0].worker.lock().unwrap().retiring);
        assert!(!slots[1].worker.lock().unwrap().retiring);
        hint("other", false, 1);
        assert_eq!(
            slots[1].worker.lock().unwrap().next.as_deref(),
            Some(Path::new("other"))
        );
        hint("other", false, 0);
        assert!(slots.iter().all(|s| s.worker.lock().unwrap().retiring));
    }

    #[test]
    fn limits_shrink_under_disk_pressure() {
        assert_eq!(capacity(GIB), 0);
        assert_eq!(capacity(3 * GIB), 1);
        assert_eq!(capacity(12 * GIB), 2);
    }
}
