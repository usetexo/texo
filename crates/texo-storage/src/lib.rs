//! Private, versioned SQLite collections. Callers own record encoding and crypto.
use anyhow::{Result, ensure};
pub use rusqlite;
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use std::{
    fs::{self, OpenOptions},
    path::{Path, PathBuf},
    time::Duration,
};

pub fn database_path(legacy: &Path) -> PathBuf {
    legacy.with_extension("sqlite3")
}

pub struct Store {
    connection: Connection,
    path: PathBuf,
}
impl Store {
    pub fn open(path: &Path, kind: &str) -> Result<Self> {
        Self::open_migrating(path, kind, &[])
    }

    /// Like [`open`], but accepts databases stamped with an older kind for the
    /// same data (a product rename changes the marker). The stamp is rewritten
    /// to the current kind in the same transaction, so this only happens once.
    pub fn open_migrating(path: &Path, kind: &str, legacy_kinds: &[&str]) -> Result<Self> {
        let marker = path.with_extension("sqlite3.migrated");
        ensure!(
            path.exists() || !marker.exists(),
            "migrated database is missing; refusing stale JSON recovery"
        );
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let mut options = OpenOptions::new();
        options.read(true).write(true).create(true).truncate(false);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        drop(options.open(path)?);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(path, fs::Permissions::from_mode(0o600))?;
        }
        let mut connection = Connection::open(path)?;
        connection.busy_timeout(Duration::from_secs(10))?;
        let version: i64 = connection.pragma_query_value(None, "user_version", |row| row.get(0))?;
        ensure!(
            (0..=1).contains(&version),
            "local database is newer than this client"
        );
        ensure!(
            !marker.exists() || version == 1,
            "migrated database is empty or damaged"
        );
        connection.pragma_update(None, "journal_mode", "WAL")?;
        connection.pragma_update(None, "synchronous", "FULL")?;
        connection.pragma_update(None, "foreign_keys", "ON")?;
        let tx = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute_batch("CREATE TABLE IF NOT EXISTS metadata(key TEXT PRIMARY KEY,value BLOB NOT NULL) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS records(collection TEXT NOT NULL,key TEXT NOT NULL,body BLOB NOT NULL,position INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(collection,key)) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS records_order ON records(collection,position,key);")?;
        ensure!(
            !marker.exists() || meta(&tx, "imported")?.is_some(),
            "migrated database lost its import checkpoint"
        );
        let saved = meta(&tx, "kind")?;
        if let Some(saved) = saved {
            if saved != kind.as_bytes() {
                ensure!(
                    legacy_kinds.iter().any(|legacy| saved == legacy.as_bytes()),
                    "wrong local database kind"
                );
                set_meta(&tx, "kind", kind.as_bytes())?;
            }
        } else {
            set_meta(&tx, "kind", kind.as_bytes())?;
        }
        if version == 0 {
            tx.pragma_update(None, "user_version", 1)?;
        }
        tx.commit()?;
        Ok(Self {
            connection,
            path: path.to_owned(),
        })
    }
    pub fn transaction<T>(
        &mut self,
        body: impl FnOnce(&Transaction<'_>) -> Result<T>,
    ) -> Result<T> {
        let tx = self
            .connection
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let result = body(&tx)?;
        tx.commit()?;
        if meta(&self.connection, "imported")?.is_some() {
            let marker = self.path.with_extension("sqlite3.migrated");
            if !marker.exists() {
                use std::io::Write;
                let mut options = OpenOptions::new();
                options.write(true).create_new(true);
                #[cfg(unix)]
                {
                    use std::os::unix::fs::OpenOptionsExt;
                    options.mode(0o600);
                }
                match options.open(&marker) {
                    Ok(mut file) => {
                        file.write_all(
                            b"SQLite is authoritative; legacy JSON is a frozen backup.\n",
                        )?;
                        file.sync_all()?;
                        if let Some(parent) = marker.parent() {
                            fs::File::open(parent)?.sync_all()?;
                        }
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                    Err(e) => return Err(e.into()),
                }
            }
        }
        Ok(result)
    }
    pub fn connection(&self) -> &Connection {
        &self.connection
    }
}
pub fn meta(db: &Connection, key: &str) -> Result<Option<Vec<u8>>> {
    Ok(db
        .query_row("SELECT value FROM metadata WHERE key=?1", [key], |r| {
            r.get(0)
        })
        .optional()?)
}
pub fn set_meta(db: &Connection, key: &str, value: &[u8]) -> Result<()> {
    db.execute("INSERT INTO metadata VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET value=excluded.value WHERE value!=excluded.value",params![key,value])?;
    Ok(())
}
pub fn get(db: &Connection, collection: &str, key: &str) -> Result<Option<Vec<u8>>> {
    Ok(db
        .query_row(
            "SELECT body FROM records WHERE collection=?1 AND key=?2",
            params![collection, key],
            |r| r.get(0),
        )
        .optional()?)
}
pub fn rows(db: &Connection, collection: &str) -> Result<Vec<(String, Vec<u8>)>> {
    Ok(db
        .prepare("SELECT key,body FROM records WHERE collection=?1 ORDER BY position,key")?
        .query_map([collection], |r| Ok((r.get(0)?, r.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?)
}
pub fn put(db: &Connection, collection: &str, key: &str, body: &[u8], position: i64) -> Result<()> {
    db.execute("INSERT INTO records VALUES (?1,?2,?3,?4) ON CONFLICT(collection,key) DO UPDATE SET body=excluded.body,position=excluded.position WHERE body!=excluded.body OR position!=excluded.position",params![collection,key,body,position])?;
    Ok(())
}
pub fn put_preserving_order(
    db: &Connection,
    collection: &str,
    key: &str,
    body: &[u8],
) -> Result<()> {
    // An existing record keeps its position. Only an actual append needs the
    // collection's maximum, served by records_order without a collection scan.
    db.execute("INSERT INTO records(collection,key,body,position) VALUES (?1,?2,?3,COALESCE((SELECT position FROM records WHERE collection=?1 AND key=?2),(SELECT COALESCE(MAX(position),-1)+1 FROM records WHERE collection=?1))) ON CONFLICT(collection,key) DO UPDATE SET body=excluded.body WHERE body!=excluded.body",params![collection,key,body])?;
    Ok(())
}
pub fn remove(db: &Connection, collection: &str, key: &str) -> Result<()> {
    db.execute(
        "DELETE FROM records WHERE collection=?1 AND key=?2",
        params![collection, key],
    )?;
    Ok(())
}

/// Overlay fields owned by the current model without dropping extensions written
/// by a newer binary. Absent optional fields must still be removed.
pub fn preserve_fields(
    raw: &serde_json::Value,
    old: &serde_json::Value,
    new: &serde_json::Value,
) -> serde_json::Value {
    match (raw.as_object(), old.as_object(), new.as_object()) {
        (Some(raw), Some(old), Some(new)) => {
            let mut merged = raw.clone();
            for key in old.keys() {
                if !new.contains_key(key) {
                    merged.remove(key);
                }
            }
            for (key, value) in new {
                merged.insert(
                    key.clone(),
                    match (raw.get(key), old.get(key)) {
                        (Some(raw), Some(old)) => preserve_fields(raw, old, value),
                        _ => value.clone(),
                    },
                );
            }
            serde_json::Value::Object(merged)
        }
        _ => new.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn existing_database_gains_order_index_without_reordering_records() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("db.sqlite3");
        let mut db = Store::open(&path, "test").unwrap();
        db.transaction(|tx| {
            put(tx, "sessions", "z", b"first", 0)?;
            put(tx, "sessions", "a", b"second", 1)?;
            put(tx, "other", "unrelated", b"other collection", 100)?;
            Ok(())
        }).unwrap();
        // A version-1 database written before this optimization has no index.
        db.connection().execute_batch("DROP INDEX records_order").unwrap();
        drop(db);
        let mut db = Store::open(&path, "test").unwrap();
        db.transaction(|tx| {
            put_preserving_order(tx, "sessions", "z", b"updated")?;
            put_preserving_order(tx, "sessions", "new", b"appended")?;
            Ok(())
        }).unwrap();
        assert_eq!(rows(db.connection(), "sessions").unwrap(), vec![
            ("z".into(), b"updated".to_vec()), ("a".into(), b"second".to_vec()),
            ("new".into(), b"appended".to_vec()),
        ]);
        assert_eq!(get(db.connection(), "other", "unrelated").unwrap(), Some(b"other collection".to_vec()));
        let mut plan = db.connection().prepare(
            "EXPLAIN QUERY PLAN SELECT key,body FROM records WHERE collection=?1 ORDER BY position,key"
        ).unwrap();
        let details = plan.query_map(["sessions"], |r| r.get::<_, String>(3)).unwrap()
            .collect::<rusqlite::Result<Vec<_>>>().unwrap();
        assert!(!details.iter().any(|s| s.contains("TEMP B-TREE")), "{details:?}");
    }
    #[test]
    #[ignore = "local SQLite timing; synthetic records in a private temporary database"]
    fn ordered_update_benchmark() {
        let root = tempfile::tempdir().unwrap();
        let mut db = Store::open(&root.path().join("bench.sqlite3"), "benchmark").unwrap();
        db.transaction(|tx| {
            for i in 0..10_000 { put(tx, "sessions", &format!("session-{i:05}"), b"old", i)?; }
            Ok(())
        }).unwrap();
        let mut samples = Vec::new();
        for run in 0..7 {
            let start = std::time::Instant::now();
            db.transaction(|tx| {
                for i in 0..200 { put_preserving_order(tx, "sessions", &format!("session-{i:05}"), format!("new-{run}").as_bytes())?; }
                Ok(())
            }).unwrap();
            samples.push(start.elapsed().as_micros());
        }
        let result = rows(db.connection(), "sessions").unwrap();
        assert_eq!(result.len(), 10_000);
        assert_eq!(result.first().unwrap().0, "session-00000");
        assert_eq!(result.last().unwrap().0, "session-09999");
        eprintln!("ordered_update records=10000 updates_per_transaction=200 samples_us={samples:?}");
    }
    #[test]
    fn failure_rolls_back_rows_and_cursor_together_and_reopen_reads_commit() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("db.sqlite3");
        let mut db = Store::open(&path, "test").unwrap();
        db.transaction(|tx| {
            put(tx, "events", "one", b"ciphertext", 0)?;
            set_meta(tx, "cursor", b"7")
        })
        .unwrap();
        assert!(
            db.transaction(|tx| -> Result<()> {
                remove(tx, "events", "one")?;
                set_meta(tx, "cursor", b"8")?;
                anyhow::bail!("injected failure")
            })
            .is_err()
        );
        drop(db);
        let db = Store::open(&path, "test").unwrap();
        assert_eq!(
            get(db.connection(), "events", "one").unwrap(),
            Some(b"ciphertext".to_vec())
        );
        assert_eq!(
            meta(db.connection(), "cursor").unwrap(),
            Some(b"7".to_vec())
        );
        assert!(Store::open(&path, "other").is_err());
    }
    #[test]
    fn schema_and_corruption_fail_closed_without_replacing_data() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("db.sqlite3");
        let db = Store::open(&path, "test").unwrap();
        db.connection
            .pragma_update(None, "user_version", 2)
            .unwrap();
        drop(db);
        let before = fs::read(&path).unwrap();
        assert!(Store::open(&path, "test").is_err());
        assert_eq!(before, fs::read(&path).unwrap());
        fs::write(&path, b"broken database").unwrap();
        assert!(Store::open(&path, "test").is_err());
        assert_eq!(fs::read(&path).unwrap(), b"broken database");
    }
    #[test]
    fn renamed_kind_is_migrated_only_when_explicitly_allowed() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("db.sqlite3");
        drop(Store::open(&path, "ctx-store-v1").unwrap());
        assert!(Store::open(&path, "texo-store-v1").is_err(), "an old kind must not silently pass");
        assert!(Store::open_migrating(&path, "texo-store-v1", &["other-store-v1"]).is_err(),
            "only the listed legacy kinds are accepted");
        let db = Store::open_migrating(&path, "texo-store-v1", &["ctx-store-v1"]).unwrap();
        assert_eq!(meta(db.connection(), "kind").unwrap().unwrap(), b"texo-store-v1");
        drop(db);
        assert!(Store::open(&path, "texo-store-v1").is_ok(), "the stamp is rewritten once");
    }
    #[test]
    fn crash_child() {
        let Some(root) = std::env::var_os("TEXO_STORAGE_CRASH_TEST") else {
            return;
        };
        let path = PathBuf::from(root).join("db.sqlite3");
        let mut db = Store::open(&path, "test").unwrap();
        db.transaction(|tx| {
            put(tx, "staged", "one", b"new ciphertext", 0)?;
            set_meta(tx, "cursor", b"8")?;
            set_meta(tx, "imported", b"1")?;
            if std::env::var("TEXO_STORAGE_CRASH_PHASE").unwrap() == "before" {
                std::process::exit(73);
            }
            Ok(())
        })
        .unwrap();
        std::process::exit(74);
    }
    #[test]
    fn process_exit_before_and_after_commit_keeps_atomic_recovery() {
        for phase in ["before", "after"] {
            let root = tempfile::tempdir().unwrap();
            let path = root.path().join("db.sqlite3");
            let mut db = Store::open(&path, "test").unwrap();
            db.transaction(|tx| {
                put(tx, "staged", "one", b"old ciphertext", 0)?;
                set_meta(tx, "cursor", b"7")
            })
            .unwrap();
            drop(db);
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "tests::crash_child"])
                .env("TEXO_STORAGE_CRASH_TEST", root.path())
                .env("TEXO_STORAGE_CRASH_PHASE", phase)
                .status()
                .unwrap();
            assert_eq!(status.code(), Some(if phase == "before" { 73 } else { 74 }));
            let db = Store::open(&path, "test").unwrap();
            assert_eq!(
                get(db.connection(), "staged", "one").unwrap().unwrap(),
                if phase == "before" {
                    b"old ciphertext"
                } else {
                    b"new ciphertext"
                }
            );
            assert_eq!(
                meta(db.connection(), "cursor").unwrap().unwrap(),
                if phase == "before" { b"7" } else { b"8" }
            );
        }
    }
    #[test]
    fn migrated_database_cannot_fall_back_to_stale_json() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("db.sqlite3");
        let mut db = Store::open(&path, "test").unwrap();
        db.transaction(|tx| set_meta(tx, "imported", b"1")).unwrap();
        drop(db);
        std::fs::remove_file(&path).unwrap();
        assert!(Store::open(&path, "test").is_err());
        std::fs::write(&path, b"").unwrap();
        assert!(Store::open(&path, "test").is_err());
    }
    #[test]
    fn unchanged_record_does_not_write_another_row() {
        let root = tempfile::tempdir().unwrap();
        let mut db = Store::open(&root.path().join("db"), "test").unwrap();
        db.transaction(|tx| put(tx, "opaque", "id", b"unreadable future bytes", 5))
            .unwrap();
        let before = db.connection.total_changes();
        db.transaction(|tx| put(tx, "opaque", "id", b"unreadable future bytes", 5))
            .unwrap();
        assert_eq!(before, db.connection.total_changes());
    }
}

#[cfg(unix)]
pub mod root_migration;
