//! File recovery wakes for journal mutations; a slow reconciliation covers
//! missing directories, watch limits and lost native notifications.
use std::collections::HashMap;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, atomic::{AtomicBool, Ordering}};

use notify::{Event, EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use tokio::sync::mpsc;

pub struct Activity {
    root: PathBuf,
    agents: PathBuf,
    watcher: Option<RecommendedWatcher>,
    watched: HashMap<PathBuf, (u64, u64)>,
    sender: mpsc::Sender<()>,
    receiver: mpsc::Receiver<()>,
    failed: Arc<AtomicBool>,
}

fn relevant(event: &Event, agents: &Path) -> bool {
    if matches!(event.kind, EventKind::Access(_)) { return false; }
    event.need_rescan() || event.paths.iter().any(|path| {
        path == agents || path.parent() == Some(agents)
            || (path.file_name().is_some_and(|name| name == "events.jsonl")
                && path.parent().and_then(Path::parent) == Some(agents))
    })
}

impl Activity {
    pub fn new(root: &Path) -> Self {
        // FSEvents reports canonical paths (not /var -> /private/var aliases).
        let root = root.canonicalize().unwrap_or_else(|_| root.to_path_buf());
        let (sender, receiver) = mpsc::channel(1);
        let mut value = Self { agents: root.join("agents"), root,
            watcher: None, watched: HashMap::new(), sender, receiver, failed: Arc::new(AtomicBool::new(false)) };
        value.reconcile(); value
    }

    pub fn reconcile(&mut self) {
        if self.failed.swap(false, Ordering::Relaxed) { self.watcher = None; self.watched.clear(); }
        if self.watcher.is_none() {
            let sender = self.sender.clone();
            let agents = self.agents.clone();
            let failed = self.failed.clone();
            self.watcher = notify::recommended_watcher(move |result: notify::Result<Event>| {
                if result.is_err() { failed.store(true, Ordering::Relaxed); }
                if result.as_ref().map_or(true, |event| relevant(event, &agents)) {
                    let _ = sender.try_send(());
                }
            }).ok();
        }
        let Some(watcher) = &mut self.watcher else { return; };
        let mut ancestor = self.root.clone();
        while !ancestor.is_dir() {
            if !ancestor.pop() { break; }
        }
        let mut desired = HashMap::new();
        for path in [ancestor, self.agents.clone()] {
            if let Ok(meta) = std::fs::metadata(&path) {
                if meta.is_dir() { desired.insert(path, (meta.dev(), meta.ino())); }
            }
        }
        self.watched.retain(|path, stamp| {
            if desired.get(path) == Some(stamp) { true }
            else { let _ = watcher.unwatch(path); false }
        });
        for (path, stamp) in desired {
            if !self.watched.contains_key(&path) {
                let mode = if path == self.agents { RecursiveMode::Recursive } else { RecursiveMode::NonRecursive };
                if watcher.watch(&path, mode).is_ok() { self.watched.insert(path, stamp); }
            }
        }
    }
    pub async fn changed(&mut self) { let _ = self.receiver.recv().await; }
    pub fn drain(&mut self) { while self.receiver.try_recv().is_ok() {} }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::time::Duration;

    #[tokio::test]
    async fn watches_append_rotation_and_recreated_agent_directory() {
        let temp = tempfile::tempdir().unwrap();
        let agents = temp.path().join("agents");
        let dir = agents.join("session");
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("events.jsonl");
        std::fs::write(&file, b"first\n").unwrap();
        let mut watch = Activity::new(temp.path());
        // Let the native backend finish registering its initial roots.
        tokio::time::sleep(Duration::from_millis(300)).await;
        watch.drain();
        std::fs::OpenOptions::new().append(true).open(&file).unwrap().write_all(b"second\n").unwrap();
        tokio::time::timeout(Duration::from_secs(5), watch.changed()).await.unwrap();
        std::fs::write(dir.join("replacement"), b"replacement\n").unwrap();
        std::fs::rename(dir.join("replacement"), &file).unwrap();
        tokio::time::timeout(Duration::from_secs(5), watch.changed()).await.unwrap();
        std::fs::remove_dir_all(&agents).unwrap();
        watch.reconcile();
        std::fs::create_dir_all(&dir).unwrap();
        watch.reconcile();
        tokio::time::sleep(Duration::from_millis(300)).await;
        watch.drain();
        std::fs::write(&file, b"new\n").unwrap();
        tokio::time::timeout(Duration::from_secs(5), watch.changed()).await.unwrap();
    }

    #[test]
    fn unrelated_agent_files_and_reads_do_not_trigger_recovery() {
        let agents = Path::new("/texo/agents");
        let mut event = Event::new(EventKind::Modify(notify::event::ModifyKind::Any))
            .add_path(agents.join("s/history.json"));
        assert!(!relevant(&event, agents));
        event.paths = vec![agents.join("s/events.jsonl")];
        assert!(relevant(&event, agents));
        event.kind = EventKind::Access(notify::event::AccessKind::Any);
        assert!(!relevant(&event, agents));
        event.kind = EventKind::Create(notify::event::CreateKind::Folder);
        event.paths = vec![agents.join("s")];
        assert!(relevant(&event, agents));
    }
}
