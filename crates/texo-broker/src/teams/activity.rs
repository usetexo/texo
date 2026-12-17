//! Parent-directory notifications also cover database creation, replacement and
//! WAL commits. data_version on a retained connection filters checkpoint noise
//! and our own reads. Separate connections have incomparable version numbers.
use crate::team_store::{TeamStore, open_database};
use anyhow::Result;
use notify::{EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use std::sync::Arc;
use std::{io::ErrorKind, os::unix::fs::MetadataExt, path::Path};
use tokio::sync::Notify;

pub(super) const TEAMS: &str = "agent-teams";
pub(super) const LEGACY: &str = "session-supervision";

pub(super) fn watch(root: &Path, wake: Arc<Notify>) -> notify::Result<RecommendedWatcher> {
    let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
        let relevant = event.map_or(true, |event| {
            event.need_rescan()
                || (!matches!(event.kind, EventKind::Access(_))
                    && event.paths.iter().any(|path| {
                        matches!(
                            path.file_name().and_then(|n| n.to_str()),
                            Some(
                                "agent-teams.sqlite3"
                                    | "agent-teams.sqlite3-wal"
                                    | "session-supervision.sqlite3"
                                    | "session-supervision.sqlite3-wal"
                            )
                        )
                    }))
        });
        if relevant {
            wake.notify_one();
        }
    })?;
    watcher.watch(root, RecursiveMode::NonRecursive)?;
    Ok(watcher)
}

#[derive(Default)]
pub(super) struct Database {
    handle: Option<((u64, u64), TeamStore)>,
    version: Option<(i64, u64)>,
}

impl Database {
    pub(super) fn store(&self) -> Option<&TeamStore> {
        self.handle.as_ref().map(|(_, store)| store)
    }

    pub(super) fn changed(&mut self, root: &Path, kind: &'static str) -> Result<bool> {
        let path = root.join(format!("{kind}.sqlite3"));
        let metadata = match path.metadata() {
            Ok(meta) => meta,
            Err(err) if err.kind() == ErrorKind::NotFound => {
                self.version = None;
                return Ok(self.handle.take().is_some());
            }
            Err(err) => return Err(err.into()),
        };
        let id = (metadata.dev(), metadata.ino());
        if self.handle.as_ref().map(|(key, _)| *key) != Some(id) {
            self.handle = Some((id, open_database(root, kind)?));
            self.version = None;
        }
        let db = self.store().unwrap().lock();
        let connection = db.connection();
        let external = connection.pragma_query_value(None, "data_version", |r| r.get(0))?;
        // data_version only advances for other connections. Our own writes
        // advance total_changes under the same Store lock.
        let version = (external, connection.total_changes());
        drop(db);
        Ok(self.version.replace(version) != Some(version))
    }
}
