//! Android's account journal host. SQLite owns the journal, clock, pending set and
//! current projection in one transaction. Mac keeps its encrypted vault adapter.
use crate::{
    commands,
    operations::{self, BasisTracker, LegacyField, Operation, ProjectionState},
};
use anyhow::{Context, Result, ensure};
use rusqlite::{Connection, OptionalExtension, Transaction, TransactionBehavior, params};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, File, OpenOptions},
    io::{BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};

const SCHEMA: i64 = 1;
const PAGE_BYTES: usize = 1024 * 1024;
const CACHE_CAPACITY: usize = 2;

#[derive(Clone, Debug, PartialEq, Eq)]
struct FileMeta {
    dev: u64,
    ino: u64,
    len: u64,
    mtime_sec: i64,
    mtime_nsec: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct DbFileStamp {
    db: FileMeta,
    db_header: [u8; 24], // SQLite bytes 24..48 (change counter, page count, freelist, schema cookie)
    wal: Option<(FileMeta, [u8; 32], [u8; 32])>, // meta + first 32B header + last 32B tail
}

#[derive(Clone)]
pub(crate) struct CachedCoreStore {
    pub(crate) basis: Vec<Operation>,
    pub(crate) basis_ids: BTreeSet<String>,
    pub(crate) basis_tracker: BasisTracker,
    pub(crate) projection_empty: ProjectionState,
}

impl CachedCoreStore {
    fn from_basis(basis: Vec<Operation>) -> Self {
        let mut basis_ids = BTreeSet::new();
        let mut basis_tracker = BasisTracker::default();
        let mut projection_empty = ProjectionState::new(BTreeMap::new());
        for op in &basis {
            basis_ids.insert(op.id.clone());
            basis_tracker.insert(op, true);
            projection_empty.insert(op, true);
        }
        Self {
            basis,
            basis_ids,
            basis_tracker,
            projection_empty,
        }
    }

    fn apply_incoming(&mut self, incoming: &[Operation]) -> (Vec<String>, Vec<String>) {
        if incoming.is_empty() {
            return (Vec::new(), Vec::new());
        }
        for op in incoming {
            self.basis_tracker.insert(op, true);
            self.projection_empty.insert(op, true);
        }
        let keep = self.basis_tracker.ids();
        let removed: Vec<String> = self.basis_ids.difference(&keep).cloned().collect();
        let added: Vec<String> = keep.difference(&self.basis_ids).cloned().collect();
        self.basis.retain(|op| keep.contains(&op.id));
        for op in incoming {
            if keep.contains(&op.id) && !self.basis_ids.contains(&op.id) {
                self.basis.push(op.clone());
            }
        }
        self.basis.sort_by(|a, b| a.id.cmp(&b.id));
        self.basis_ids = keep;
        (removed, added)
    }
}

type CacheKey = (PathBuf, String);
static CORE_CACHE: Mutex<Vec<(CacheKey, DbFileStamp, Arc<CachedCoreStore>)>> =
    Mutex::new(Vec::new());

#[cfg(unix)]
fn file_meta(meta: &fs::Metadata) -> FileMeta {
    use std::os::unix::fs::MetadataExt;
    FileMeta {
        dev: meta.dev(),
        ino: meta.ino(),
        len: meta.len(),
        mtime_sec: meta.mtime(),
        mtime_nsec: meta.mtime_nsec() as u32,
    }
}

#[cfg(not(unix))]
fn file_meta(meta: &fs::Metadata) -> FileMeta {
    let dur = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .unwrap_or_default();
    FileMeta {
        dev: 0,
        ino: 0,
        len: meta.len(),
        mtime_sec: dur.as_secs() as i64,
        mtime_nsec: dur.subsec_nanos(),
    }
}

fn read_db_stamp(root: &Path, account: &str) -> Option<DbFileStamp> {
    let db_path = root.join(format!("{account}.sqlite3"));
    let mut db_file = File::open(&db_path).ok()?;
    let db = file_meta(&db_file.metadata().ok()?);
    if db.len < 48 {
        return None;
    }
    let mut db_header = [0u8; 24];
    db_file.seek(SeekFrom::Start(24)).ok()?;
    db_file.read_exact(&mut db_header).ok()?;

    let wal_path = root.join(format!("{account}.sqlite3-wal"));
    let wal = match File::open(&wal_path) {
        Ok(mut wf) => {
            let wm = file_meta(&wf.metadata().ok()?);
            let mut head = [0u8; 32];
            let mut tail = [0u8; 32];
            if wm.len >= 32 {
                wf.read_exact(&mut head).ok()?;
                wf.seek(SeekFrom::Start(wm.len - 32)).ok()?;
                wf.read_exact(&mut tail).ok()?;
            } else if wm.len > 0 {
                wf.read_exact(&mut head[..wm.len as usize]).ok()?;
            }
            Some((wm, head, tail))
        }
        Err(_) => None,
    };
    Some(DbFileStamp { db, db_header, wal })
}

fn cache_get(root: &Path, account: &str, stamp: &DbFileStamp) -> Option<Arc<CachedCoreStore>> {
    let mut guard = CORE_CACHE.lock().ok()?;
    let key = (root.to_path_buf(), account.to_string());
    if let Some(pos) = guard.iter().position(|(k, s, _)| k == &key && s == stamp) {
        let entry = guard.remove(pos);
        let value = Arc::clone(&entry.2);
        guard.push(entry);
        return Some(value);
    }
    None
}

fn cache_put(root: &Path, account: &str, stamp: DbFileStamp, store: Arc<CachedCoreStore>) {
    if let Ok(mut guard) = CORE_CACHE.lock() {
        let key = (root.to_path_buf(), account.to_string());
        guard.retain(|(k, _, _)| k != &key);
        while guard.len() >= CACHE_CAPACITY {
            guard.remove(0);
        }
        guard.push((key, stamp, store));
    }
}

fn lock_directory(root: &Path, account: &str) -> Result<File> {
    ensure!(
        account.len() == 64 && account.bytes().all(|b| b.is_ascii_hexdigit()),
        "invalid account fingerprint"
    );
    fs::create_dir_all(root).context("无法创建本地布局数据库")?;
    let directory = File::open(root)?;
    rustix::fs::flock(&directory, rustix::fs::FlockOperation::LockExclusive)?;
    Ok(directory)
}

fn open_connection(root: &Path, account: &str) -> Result<Connection> {
    let path = root.join(format!("{account}.sqlite3"));
    let mut options = OpenOptions::new();
    options.write(true).read(true).create(true).truncate(false);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    drop(options.open(&path)?);
    let connection = Connection::open(&path)?;
    connection.busy_timeout(Duration::from_secs(5))?;
    let version: i64 = connection.pragma_query_value(None, "user_version", |r| r.get(0))?;
    ensure!(
        version <= SCHEMA,
        "workspace database schema is newer than this client"
    );
    connection.pragma_update(None, "journal_mode", "WAL")?;
    connection.pragma_update(None, "synchronous", "FULL")?;
    connection.pragma_update(None, "foreign_keys", "ON")?;
    Ok(connection)
}

#[derive(Deserialize)]
struct LegacyState {
    actor: String,
    #[serde(default)]
    operations: Vec<Value>,
    #[serde(default)]
    pending: BTreeSet<String>,
    #[serde(default)]
    account: String,
    #[serde(default)]
    revision: u64,
    #[serde(flatten)]
    extra: BTreeMap<String, Value>,
}

fn open(root: &Path, account: &str) -> Result<(File, Connection)> {
    let directory = lock_directory(root, account)?;
    let connection = open_connection(root, account)?;
    Ok((directory, connection))
}

fn basis(tx: &Transaction<'_>) -> Result<Vec<Operation>> {
    let mut statement =
        tx.prepare("SELECT o.raw FROM basis b JOIN operations o ON o.id=b.id ORDER BY b.id")?;
    let mut result = Vec::new();
    for raw in statement.query_map([], |r| r.get::<_, String>(0))? {
        let op: Operation = serde_json::from_str(&raw?)?;
        ensure!(op.valid(), "invalid persisted workspace operation");
        result.push(op);
    }
    Ok(result)
}

fn apply_basis_delta(tx: &Transaction<'_>, removed: &[String], added: &[String]) -> Result<()> {
    if !removed.is_empty() {
        let mut del = tx.prepare("DELETE FROM basis WHERE id=?1")?;
        for id in removed {
            del.execute([id])?;
        }
    }
    if !added.is_empty() {
        let mut ins = tx.prepare("INSERT OR IGNORE INTO basis(id) VALUES (?1)")?;
        for id in added {
            ins.execute([id])?;
        }
    }
    Ok(())
}

fn update_basis(tx: &Transaction<'_>, incoming: &[Operation]) -> Result<()> {
    if incoming.is_empty() {
        return Ok(());
    }
    let existing = basis(tx)?;
    let old_ids: BTreeSet<String> = existing.iter().map(|op| op.id.clone()).collect();
    let mut tracker = BasisTracker::default();
    for op in &existing {
        tracker.insert(op, true);
    }
    for op in incoming {
        tracker.insert(op, op.valid());
    }
    let keep = tracker.ids();
    let removed: Vec<String> = old_ids.difference(&keep).cloned().collect();
    let added: Vec<String> = keep.difference(&old_ids).cloned().collect();
    apply_basis_delta(tx, &removed, &added)
}

fn insert(tx: &Transaction<'_>, raw: &Value, strict: bool) -> Result<Option<Operation>> {
    let op: Operation = serde_json::from_value(raw.clone())?;
    if !op.valid() {
        ensure!(!strict, "invalid persisted workspace operation");
        return Ok(None);
    }
    let existing: Option<String> = tx
        .query_row("SELECT raw FROM operations WHERE id=?1", [&op.id], |r| {
            r.get(0)
        })
        .optional()?;
    if let Some(existing) = existing {
        ensure!(
            serde_json::from_str::<Value>(&existing)? == *raw,
            "布局操作 ID 内容冲突"
        );
        return Ok(None);
    }
    tx.execute(
        "INSERT INTO operations(id, raw) VALUES (?1, ?2)",
        params![op.id, serde_json::to_string(raw)?],
    )?;
    tx.execute("UPDATE journal SET operation_count=operation_count+1, counter=max(counter, ?1) WHERE singleton=1", [op.counter])?;
    Ok(Some(op))
}

fn initialize(tx: &Transaction<'_>, root: &Path, account: &str) -> Result<()> {
    tx.execute_batch("CREATE TABLE IF NOT EXISTS journal(
        singleton INTEGER PRIMARY KEY CHECK(singleton=1), account TEXT NOT NULL, actor TEXT NOT NULL,
        revision INTEGER NOT NULL, counter INTEGER NOT NULL, operation_count INTEGER NOT NULL, extra TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS operations(id TEXT PRIMARY KEY, raw TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS pending(id TEXT PRIMARY KEY REFERENCES operations(id)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS basis(id TEXT PRIMARY KEY REFERENCES operations(id)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS view_stamp(singleton INTEGER PRIMARY KEY CHECK(singleton=1), revision INTEGER NOT NULL, aliases TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS view_fields(path TEXT PRIMARY KEY, value TEXT, time INTEGER NOT NULL, writer TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS inactive(id TEXT PRIMARY KEY) WITHOUT ROWID;")?;
    let saved: Option<String> = tx
        .query_row("SELECT account FROM journal WHERE singleton=1", [], |r| {
            r.get(0)
        })
        .optional()?;
    if let Some(saved) = saved {
        ensure!(
            saved == account,
            "workspace journal belongs to another account"
        );
        return Ok(());
    }
    let path = root.join(format!("{account}.json"));
    let legacy: Option<LegacyState> = if path.exists() {
        Some(serde_json::from_reader(BufReader::new(File::open(&path)?))?)
    } else {
        None
    };
    let (actor, revision, extra) = if let Some(old) = &legacy {
        ensure!(
            old.account.is_empty() || old.account == account,
            "workspace journal belongs to another account"
        );
        (
            old.actor.clone(),
            i64::try_from(old.revision)?,
            serde_json::to_string(&old.extra)?,
        )
    } else {
        use rand::Rng;
        (
            format!("android-{:032x}", rand::rng().random::<u128>()),
            0,
            "{}".into(),
        )
    };
    ensure!(!actor.is_empty(), "missing journal actor");
    tx.execute(
        "INSERT INTO journal VALUES (1, ?1, ?2, ?3, 0, 0, ?4)",
        params![account, actor, revision, extra],
    )?;
    if let Some(old) = legacy {
        let mut batch = Vec::new();
        for raw in old.operations {
            if let Some(op) = insert(tx, &raw, true)? {
                batch.push(op);
            }
            if batch.len() == 256 {
                update_basis(tx, &batch)?;
                batch.clear();
            }
        }
        update_basis(tx, &batch)?;
        for id in old.pending {
            tx.execute("INSERT INTO pending(id) VALUES (?1)", [id])?;
        }
    }
    tx.pragma_update(None, "user_version", SCHEMA)?;
    // The legacy bytes remain untouched as a migration backup. Once committed,
    // the database is authoritative; a damaged DB must never fall back to JSON.
    Ok(())
}

fn sync_view_tables(
    tx: &Transaction<'_>,
    revision: i64,
    aliases_key: &str,
    visible: &BTreeMap<String, operations::Register>,
    deleted: &BTreeSet<Vec<String>>,
    inactive: &BTreeSet<String>,
) -> Result<()> {
    let mut desired_fields: BTreeMap<String, (Option<String>, i64, String)> = BTreeMap::new();
    for (path, register) in visible {
        desired_fields.insert(
            path.clone(),
            (
                register.value.clone(),
                register.counter,
                register.actor.clone(),
            ),
        );
    }
    for path in deleted.iter().filter(|path| path[0] == "workspace") {
        desired_fields.insert(
            operations::key(&[path.clone(), vec!["name".into()]].concat()),
            (None, 0, "deleted".into()),
        );
    }

    let mut existing_fields: BTreeMap<String, (Option<String>, i64, String)> = BTreeMap::new();
    {
        let mut select = tx.prepare("SELECT path, value, time, writer FROM view_fields")?;
        for row in select.query_map([], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, Option<String>>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, String>(3)?,
            ))
        })? {
            let (path, value, time, writer) = row?;
            existing_fields.insert(path, (value, time, writer));
        }
    }
    {
        let mut del = tx.prepare("DELETE FROM view_fields WHERE path=?1")?;
        for path in existing_fields.keys() {
            if !desired_fields.contains_key(path) {
                del.execute([path])?;
            }
        }
    }
    {
        let mut save = tx.prepare("INSERT OR REPLACE INTO view_fields VALUES (?1, ?2, ?3, ?4)")?;
        for (path, desired) in &desired_fields {
            if existing_fields.get(path) != Some(desired) {
                save.execute(params![path, desired.0, desired.1, desired.2])?;
            }
        }
    }

    let existing_inactive: BTreeSet<String> = {
        let mut select = tx.prepare("SELECT id FROM inactive")?;
        select
            .query_map([], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<_>>()?
    };
    {
        let mut del = tx.prepare("DELETE FROM inactive WHERE id=?1")?;
        for id in existing_inactive.difference(inactive) {
            del.execute([id])?;
        }
    }
    {
        let mut ins = tx.prepare("INSERT INTO inactive VALUES (?1)")?;
        for id in inactive.difference(&existing_inactive) {
            ins.execute([id])?;
        }
    }

    tx.execute(
        "INSERT OR REPLACE INTO view_stamp VALUES (1, ?1, ?2)",
        params![revision, aliases_key],
    )?;
    Ok(())
}

fn visible_field_values(
    visible: &BTreeMap<String, operations::Register>,
    deleted: &BTreeSet<Vec<String>>,
) -> BTreeMap<String, Option<String>> {
    let mut values: BTreeMap<String, Option<String>> = visible
        .iter()
        .map(|(path, reg)| (path.clone(), reg.value.clone()))
        .collect();
    for path in deleted.iter().filter(|path| path[0] == "workspace") {
        values.insert(
            operations::key(&[path.clone(), vec!["name".into()]].concat()),
            None,
        );
    }
    values
}

fn state(
    tx: &Transaction<'_>,
    aliases: &BTreeMap<String, String>,
    cached_store: Option<&CachedCoreStore>,
) -> Result<Value> {
    let (actor, revision, count): (String, i64, i64) = tx.query_row(
        "SELECT actor, revision, operation_count FROM journal WHERE singleton=1",
        [],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
    )?;
    let aliases_key = serde_json::to_string(aliases)?;
    let current: Option<(i64, String)> = tx
        .query_row(
            "SELECT revision, aliases FROM view_stamp WHERE singleton=1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    if current != Some((revision, aliases_key.clone())) {
        if aliases.is_empty() {
            if let Some(store) = cached_store {
                sync_view_tables(
                    tx,
                    revision,
                    &aliases_key,
                    &store.projection_empty.visible,
                    &store.projection_empty.deleted,
                    &store.projection_empty.inactive,
                )?;
            } else {
                let b = basis(tx)?;
                let projected = operations::project(&b, aliases);
                let inactive = operations::inactive_from_projection(&projected);
                sync_view_tables(
                    tx,
                    revision,
                    &aliases_key,
                    &projected.visible,
                    &projected.deleted,
                    &inactive,
                )?;
            }
        } else {
            let loaded;
            let b: &[Operation] = match cached_store {
                Some(store) => &store.basis,
                None => {
                    loaded = basis(tx)?;
                    &loaded
                }
            };
            let projected = operations::project(b, aliases);
            let inactive = operations::inactive_from_projection(&projected);
            sync_view_tables(
                tx,
                revision,
                &aliases_key,
                &projected.visible,
                &projected.deleted,
                &inactive,
            )?;
        }
    }
    let mut fields = BTreeMap::new();
    let mut select =
        tx.prepare("SELECT path, value, time, writer FROM view_fields ORDER BY path")?;
    for row in select.query_map([], |r| {
        Ok((
            r.get::<_, String>(0)?,
            r.get::<_, Option<String>>(1)?,
            r.get::<_, i64>(2)?,
            r.get::<_, String>(3)?,
        ))
    })? {
        let (path, value, time, writer) = row?;
        fields.insert(path, json!({"value":value,"time":time,"writer":writer}));
    }
    let strings = |sql: &str| -> Result<Vec<String>> {
        Ok(tx
            .prepare(sql)?
            .query_map([], |r| r.get(0))?
            .collect::<rusqlite::Result<_>>()?)
    };
    Ok(
        json!({"actor":actor,"revision":revision,"operationCount":count,
        "pending":strings("SELECT id FROM pending ORDER BY id")?,
        "layout":{"kind":"workspace-layout","fields":fields},
        "inactive":strings("SELECT id FROM inactive ORDER BY id")?}),
    )
}

/// Mutations, derived view, monotonic clock and ACK removal commit together.
/// A response is returned only after SQLite's FULL durability barrier succeeds.
pub fn apply(root: &Path, account: &str, request: Value) -> Result<Value> {
    let directory = lock_directory(root, account)?;
    let pre_stamp = read_db_stamp(root, account);
    let mut cached_store: Option<CachedCoreStore> = pre_stamp
        .as_ref()
        .and_then(|s| cache_get(root, account, s))
        .map(|arc| (*arc).clone());

    let mut connection = open_connection(root, account)?;
    let tx = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
    initialize(&tx, root, account)?;
    let mut changed = false;
    let mut incoming = Vec::new();
    for raw in request["incoming"].as_array().into_iter().flatten() {
        if let Some(op) = insert(&tx, raw, false)? {
            incoming.push(op);
            changed = true;
        }
    }
    if !incoming.is_empty() {
        let store = match &mut cached_store {
            Some(s) => s,
            None => cached_store.insert(CachedCoreStore::from_basis(basis(&tx)?)),
        };
        let (removed, added) = store.apply_incoming(&incoming);
        apply_basis_delta(&tx, &removed, &added)?;
    }
    for id in request["acknowledged"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
    {
        changed |= tx.execute("DELETE FROM pending WHERE id=?1", [id])? != 0;
    }
    let legacy: BTreeMap<String, LegacyField> =
        serde_json::from_value(request.get("legacy").cloned().unwrap_or_else(|| json!({})))?;
    if !legacy.is_empty() {
        let store = match &mut cached_store {
            Some(s) => s,
            None => cached_store.insert(CachedCoreStore::from_basis(basis(&tx)?)),
        };
        let domains = store
            .basis
            .iter()
            .flat_map(|op| op.changes.iter().map(|c| operations::domain(&c.path)))
            .collect();
        if let Some(seed) = operations::seed(legacy, BTreeMap::new(), domains)? {
            let raw = serde_json::to_value(&seed)?;
            if let Some(op) = insert(&tx, &raw, true)? {
                let (removed, added) = store.apply_incoming(std::slice::from_ref(&op));
                apply_basis_delta(&tx, &removed, &added)?;
                tx.execute("INSERT INTO pending VALUES (?1)", [&seed.id])?;
                changed = true;
            }
        }
    }
    let aliases: BTreeMap<String, String> =
        serde_json::from_value(request.get("aliases").cloned().unwrap_or_else(|| json!({})))?;
    if let Some(command) = request.get("command") {
        let (actor, clock): (String, i64) = tx.query_row(
            "SELECT actor,counter FROM journal WHERE singleton=1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        let clock = clock
            .checked_add(1)
            .filter(|n| *n < i64::MAX)
            .context("布局版本超出范围")?;
        let store = match &mut cached_store {
            Some(s) => s,
            None => cached_store.insert(CachedCoreStore::from_basis(basis(&tx)?)),
        };
        let fields = if aliases.is_empty() {
            store.projection_empty.fields.clone()
        } else {
            operations::project(&store.basis, &aliases).fields
        };
        let op = commands::build(
            command.clone(),
            fields,
            &actor,
            clock,
            request["owner"].as_str().context("missing owner")?,
            &aliases,
        )?;
        let raw = serde_json::to_value(&op)?;
        ensure!(
            insert(&tx, &raw, true)?.is_some(),
            "duplicate command operation"
        );
        let (removed, added) = store.apply_incoming(std::slice::from_ref(&op));
        apply_basis_delta(&tx, &removed, &added)?;
        tx.execute("INSERT INTO pending VALUES (?1)", [&op.id])?;
        changed = true;
    }
    if changed {
        let revision: i64 =
            tx.query_row("SELECT revision FROM journal WHERE singleton=1", [], |r| {
                r.get(0)
            })?;
        let next = revision
            .checked_add(1)
            .context("journal revision overflow")?;
        tx.execute("UPDATE journal SET revision=?1 WHERE singleton=1", [next])?;
    }
    let result = state(&tx, &aliases, cached_store.as_ref())?;
    tx.commit()?;
    directory.sync_all()?;
    drop(connection);
    if let (Some(store), Some(post_stamp)) = (cached_store, read_db_stamp(root, account)) {
        cache_put(root, account, post_stamp, Arc::new(store));
    }
    Ok(result)
}

/// Single-transaction mirror of native operations into the Core store.
/// Returns `true` iff the visible layout field values changed.
pub fn merge_operations(root: &Path, account: &str, operations: &[Value]) -> Result<bool> {
    if operations.is_empty() {
        return Ok(false);
    }
    let directory = lock_directory(root, account)?;
    let pre_stamp = read_db_stamp(root, account);
    let mut cached_store: Option<CachedCoreStore> = pre_stamp
        .as_ref()
        .and_then(|s| cache_get(root, account, s))
        .map(|arc| (*arc).clone());

    let mut connection = open_connection(root, account)?;
    let tx = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
    initialize(&tx, root, account)?;

    let mut incoming = Vec::new();
    for raw in operations {
        if let Some(op) = insert(&tx, raw, false)? {
            incoming.push(op);
        }
    }
    if incoming.is_empty() {
        tx.commit()?;
        drop(connection);
        return Ok(false);
    }

    let store = match &mut cached_store {
        Some(s) => s,
        None => cached_store.insert(CachedCoreStore::from_basis(basis(&tx)?)),
    };
    let before_visible = visible_field_values(
        &store.projection_empty.visible,
        &store.projection_empty.deleted,
    );
    let (removed, added) = store.apply_incoming(&incoming);
    apply_basis_delta(&tx, &removed, &added)?;
    let revision: i64 =
        tx.query_row("SELECT revision FROM journal WHERE singleton=1", [], |r| {
            r.get(0)
        })?;
    let next = revision
        .checked_add(1)
        .context("journal revision overflow")?;
    tx.execute("UPDATE journal SET revision=?1 WHERE singleton=1", [next])?;
    sync_view_tables(
        &tx,
        next,
        "{}",
        &store.projection_empty.visible,
        &store.projection_empty.deleted,
        &store.projection_empty.inactive,
    )?;
    let after_visible = visible_field_values(
        &store.projection_empty.visible,
        &store.projection_empty.deleted,
    );
    let visible_changed = before_visible != after_visible;
    tx.commit()?;
    directory.sync_all()?;
    drop(connection);
    if let (Some(store), Some(post_stamp)) = (cached_store, read_db_stamp(root, account)) {
        cache_put(root, account, post_stamp, Arc::new(store));
    }
    Ok(visible_changed)
}

/// Stamp-verified cached checkpoint basis for preparing a native edit in-process.
pub(crate) fn operation_context_cached(root: &Path, account: &str) -> Result<Arc<CachedCoreStore>> {
    let directory = lock_directory(root, account)?;
    if let Some(stamp) = read_db_stamp(root, account) {
        if let Some(hit) = cache_get(root, account, &stamp) {
            drop(directory);
            return Ok(hit);
        }
    }
    let mut connection = open_connection(root, account)?;
    let tx = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
    initialize(&tx, root, account)?;
    let loaded = basis(&tx)?;
    tx.commit()?;
    drop(connection);
    let store = Arc::new(CachedCoreStore::from_basis(loaded));
    if let Some(post_stamp) = read_db_stamp(root, account) {
        cache_put(root, account, post_stamp, Arc::clone(&store));
    }
    drop(directory);
    Ok(store)
}

/// Checkpoint basis for preparing a native edit, never the full history.
pub fn operation_context(root: &Path, account: &str) -> Result<Vec<Operation>> {
    Ok(operation_context_cached(root, account)?.basis.clone())
}

/// Stable keyset pages, bounded by rows AND bytes. No API exports the full log.
pub fn page(root: &Path, account: &str, request: Value) -> Result<Value> {
    let (directory, mut connection) = open(root, account)?;
    let tx = connection.transaction_with_behavior(TransactionBehavior::Immediate)?;
    initialize(&tx, root, account)?;
    let after = request["after"].as_str().unwrap_or("");
    let limit = request["limit"].as_u64().unwrap_or(256);
    ensure!((1..=256).contains(&limit), "invalid journal page limit");
    let sql = if request["pendingOnly"].as_bool().unwrap_or(true) {
        "SELECT o.raw FROM pending p JOIN operations o ON o.id=p.id WHERE p.id>?1 ORDER BY p.id LIMIT ?2"
    } else {
        "SELECT raw FROM operations WHERE id>?1 ORDER BY id LIMIT ?2"
    };
    let mut result = Vec::<Value>::new();
    let mut bytes = 0;
    {
        let mut statement = tx.prepare(sql)?;
        for raw in statement.query_map(params![after, limit], |r| r.get::<_, String>(0))? {
            let raw = raw?;
            if !result.is_empty() && bytes + raw.len() > PAGE_BYTES {
                break;
            }
            bytes += raw.len();
            result.push(serde_json::from_str(&raw)?);
        }
    }
    tx.commit()?;
    directory.sync_all()?;
    Ok(serde_json::to_value(result)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture() -> (std::path::PathBuf, String, Value) {
        let root =
            std::env::temp_dir().join(format!("texo-sqlite-store-{}", rand::random::<u128>()));
        fs::create_dir_all(&root).unwrap();
        let account = "a".repeat(64);
        let op = json!({"kind":"workspace-operation-v1","id":"existing","actor":"original-android","counter":7,"intent":"edit","changes":[{"path":["workspace","one","name"],"value":operations::value(&json!("old"))}],"futureMetadata":{"keep":true}});
        fs::write(root.join(format!("{account}.json")), serde_json::to_vec(&json!({"actor":"original-android","operations":[op.clone()],"pending":["existing"],"futureRoot":{"keep":true}})).unwrap()).unwrap();
        (root, account, op)
    }
    fn edit(name: &str) -> Value {
        json!({"command":{"op":"rename_workspace","workspace":"one","name":name},"owner":"core","aliases":{}})
    }
    #[test]
    fn migration_is_atomic_preserves_unknown_fields_and_never_reimports_the_backup() {
        let (root, account, op) = fixture();
        let old = root.join(format!("{account}.json"));
        let before = fs::read(&old).unwrap();
        let state = apply(&root, &account, json!({})).unwrap();
        assert_eq!(state["actor"], "original-android");
        assert_eq!(state["pending"], json!(["existing"]));
        assert_eq!(
            page(&root, &account, json!({"pendingOnly":false})).unwrap(),
            json!([op])
        );
        let (_, db) = open(&root, &account).unwrap();
        let extra: String = db
            .query_row("SELECT extra FROM journal", [], |r| r.get(0))
            .unwrap();
        assert_eq!(
            serde_json::from_str::<Value>(&extra).unwrap(),
            json!({"futureRoot":{"keep":true}})
        );
        drop(db);
        apply(&root, &account, edit("new")).unwrap();
        assert_eq!(fs::read(&old).unwrap(), before);
        fs::write(&old, b"backup is no longer the active journal").unwrap();
        let restored = apply(&root, &account, json!({})).unwrap();
        assert_eq!(restored["operationCount"], 2);
        assert_eq!(
            restored["layout"]["fields"]
                [operations::key(&["workspace".into(), "one".into(), "name".into()])]["value"],
            operations::value(&json!("new"))
        );
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn conflicts_and_transaction_failure_do_not_ack_or_advance_the_clock() {
        let (root, account, op) = fixture();
        let before = apply(&root, &account, json!({})).unwrap();
        let mut conflicting = op.clone();
        conflicting["actor"] = json!("other");
        assert!(
            apply(
                &root,
                &account,
                json!({"incoming":[conflicting],"acknowledged":["existing"]})
            )
            .is_err()
        );
        assert_eq!(apply(&root, &account, json!({})).unwrap(), before);
        let (_, db) = open(&root, &account).unwrap();
        // Fail AFTER inserting the operation/clock, at the durable pending barrier.
        db.execute_batch("CREATE TRIGGER reject_pending BEFORE INSERT ON pending BEGIN SELECT RAISE(ABORT, 'injected failure'); END;").unwrap();
        drop(db);
        assert!(apply(&root, &account, edit("failed")).is_err());
        assert_eq!(apply(&root, &account, json!({})).unwrap(), before);
        let (_, db) = open(&root, &account).unwrap();
        db.execute_batch("DROP TRIGGER reject_pending").unwrap();
        drop(db);
        apply(&root, &account, edit("saved")).unwrap();
        let all = page(&root, &account, json!({"pendingOnly":false})).unwrap();
        assert_eq!(all.as_array().unwrap().len(), 2);
        assert!(all.as_array().unwrap().iter().any(|op| op["counter"] == 8));
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn concurrent_commands_use_one_clock_and_ack_only_the_ids_named() {
        let (root, account, op) = fixture();
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
        let jobs: Vec<_> = ["a", "b"]
            .into_iter()
            .map(|name| {
                let (root, account, barrier) = (root.clone(), account.clone(), barrier.clone());
                std::thread::spawn(move || {
                    barrier.wait();
                    apply(&root, &account, edit(name)).unwrap();
                })
            })
            .collect();
        for job in jobs {
            job.join().unwrap();
        }
        let state = apply(&root, &account, json!({"incoming":[op],"acknowledged":[]})).unwrap();
        assert_eq!(state["pending"].as_array().unwrap().len(), 3);
        let page = page(&root, &account, json!({"pendingOnly":false})).unwrap();
        let mut clocks: Vec<_> = page
            .as_array()
            .unwrap()
            .iter()
            .map(|o| o["counter"].as_i64().unwrap())
            .collect();
        clocks.sort();
        assert_eq!(clocks, vec![7, 8, 9]);
        let state = apply(&root, &account, json!({"acknowledged":["existing"]})).unwrap();
        assert_eq!(state["pending"].as_array().unwrap().len(), 2);
        let other = apply(&root, &"b".repeat(64), json!({})).unwrap();
        assert_eq!(other["operationCount"], 0);
        assert_eq!(other["pending"], json!([]));
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn failed_migration_and_corrupt_database_never_replace_the_legacy_bytes() {
        let (root, account, op) = fixture();
        let old = root.join(format!("{account}.json"));
        let mut conflict = op.clone();
        conflict["counter"] = json!(8);
        let broken = json!({"actor":"original","operations":[op,conflict],"pending":["existing"]});
        fs::write(&old, serde_json::to_vec(&broken).unwrap()).unwrap();
        let bytes = fs::read(&old).unwrap();
        assert!(apply(&root, &account, json!({})).is_err());
        assert_eq!(fs::read(&old).unwrap(), bytes);
        let (_, db) = open(&root, &account).unwrap();
        let exists: i64 = db
            .query_row(
                "SELECT count(*) FROM sqlite_master WHERE name='journal'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(exists, 0);
        drop(db);
        fs::write(root.join(format!("{account}.sqlite3")), b"invalid database").unwrap();
        assert!(apply(&root, &account, json!({})).is_err());
        assert_eq!(fs::read(&old).unwrap(), bytes);
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn bounded_pages_and_materialized_view_do_not_export_or_replay_the_full_history() {
        let (root, account, op) = fixture();
        let mut incoming = Vec::new();
        for i in 0..1500 {
            let mut raw = op.clone();
            raw["id"] = json!(format!("history-{i:05}"));
            raw["counter"] = json!(10 + i);
            incoming.push(raw);
        }
        let state = apply(&root, &account, json!({"incoming":incoming})).unwrap();
        assert_eq!(state["operationCount"], 1501);
        assert!(serde_json::to_vec(&state).unwrap().len() < 2000);
        let (_, db) = open(&root, &account).unwrap();
        let basis: i64 = db
            .query_row("SELECT count(*) FROM basis", [], |r| r.get(0))
            .unwrap();
        assert!(basis < 5);
        // A cold cache read must not deserialize old log rows. The projection and
        // immutable log are independently inspectable in this isolated fixture.
        db.execute(
            "UPDATE operations SET raw='unreadable old row' WHERE id='history-00000'",
            [],
        )
        .unwrap();
        drop(db);
        assert_eq!(apply(&root, &account, json!({})).unwrap(), state);
        let pending = page(&root, &account, json!({})).unwrap();
        assert_eq!(pending.as_array().unwrap().len(), 1);
        assert!(page(&root, &account, json!({"limit":257})).is_err());
        fs::remove_dir_all(root).unwrap();
    }
    #[test]
    fn page_byte_budget_and_single_large_operation_are_atomic() {
        let (root, account, op) = fixture();
        let mut rows = Vec::new();
        for i in 0..4 {
            let mut raw = op.clone();
            raw["id"] = json!(format!("large-{i}"));
            raw["counter"] = json!(10 + i);
            raw["changes"][0]["value"] = json!(operations::value(&json!("x".repeat(600_000))));
            rows.push(raw);
        }
        apply(&root, &account, json!({"incoming":rows})).unwrap();
        let mut after = String::new();
        let mut count = 0;
        loop {
            let batch = page(&root, &account, json!({"pendingOnly":false,"after":after})).unwrap();
            let values = batch.as_array().unwrap();
            if values.is_empty() {
                break;
            }
            assert!(
                values.len() == 1 || serde_json::to_vec(&batch).unwrap().len() <= PAGE_BYTES + 256
            );
            count += values.len();
            after = values.last().unwrap()["id"].as_str().unwrap().into();
        }
        assert_eq!(count, 5);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn crash_child() {
        let Ok(root) = std::env::var("TEXO_SQLITE_CRASH_ROOT") else {
            return;
        };
        let root = Path::new(&root);
        let account = "a".repeat(64);
        let (_directory, mut db) = open(root, &account).unwrap();
        let tx = db
            .transaction_with_behavior(TransactionBehavior::Immediate)
            .unwrap();
        initialize(&tx, root, &account).unwrap();
        let raw = json!({"kind":"workspace-operation-v1","id":"interrupted","actor":"original-android","counter":8,"intent":"edit","changes":[{"path":["workspace","one","name"],"value":operations::value(&json!("after crash"))}]});
        let op = insert(&tx, &raw, true).unwrap().unwrap();
        update_basis(&tx, &[op]).unwrap();
        tx.execute("INSERT INTO pending VALUES ('interrupted')", [])
            .unwrap();
        tx.execute("UPDATE journal SET revision=revision+1", [])
            .unwrap();
        if std::env::var("TEXO_SQLITE_CRASH_COMMIT").unwrap() == "1" {
            tx.commit().unwrap();
        }
        // Exit without running the transaction/connection destructors.
        std::process::exit(86);
    }

    #[test]
    fn process_death_rolls_back_uncommitted_work_and_recovers_committed_wal() {
        let (root, account, _) = fixture();
        let before = apply(&root, &account, json!({})).unwrap();
        for commit in ["0", "1"] {
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "file_store::tests::crash_child"])
                .env("TEXO_SQLITE_CRASH_ROOT", &root)
                .env("TEXO_SQLITE_CRASH_COMMIT", commit)
                .stdout(std::process::Stdio::null())
                .status()
                .unwrap();
            assert_eq!(status.code(), Some(86));
            let restored = apply(&root, &account, json!({})).unwrap();
            if commit == "0" {
                assert_eq!(restored, before);
            } else {
                assert_eq!(restored["operationCount"], 2);
                assert_eq!(restored["pending"], json!(["existing", "interrupted"]));
                assert_eq!(restored["actor"], before["actor"]);
            }
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn incremental_basis_matches_full_replay_with_aliases_seeds_and_lifecycle() {
        let (root, account, op) = fixture();
        let mut full = vec![serde_json::from_value::<Operation>(op.clone()).unwrap()];
        for i in 0..80 {
            let identity = if i % 2 == 0 {
                "remote:core/tab"
            } else {
                "stable/tab"
            };
            let field = if i % 7 == 0 {
                "archived"
            } else if i % 11 == 0 {
                "deleted"
            } else {
                "workspace"
            };
            let value = if field == "workspace" {
                json!(format!("w{}", i % 3))
            } else {
                json!(i % 3 == 0)
            };
            let raw = json!({"kind":"workspace-operation-v1","id":format!("op-{i}"),"actor":format!("actor{}",i%3),"counter":i+10,"intent":if i%5==0 {"seed"} else {"edit"},"changes":[{"path":["session",identity,field],"value":operations::value(&value),"legacyTime":i,"legacyWriter":"old"}]});
            full.push(serde_json::from_value(raw.clone()).unwrap());
            for aliases in [
                BTreeMap::new(),
                BTreeMap::from([("core".into(), "stable".into())]),
            ] {
                let state =
                    apply(&root, &account, json!({"incoming":[raw],"aliases":aliases})).unwrap();
                let expected = operations::project(&full, &aliases);
                let actual: BTreeMap<String, Value> =
                    serde_json::from_value(state["layout"]["fields"].clone()).unwrap();
                assert_eq!(actual.len(), expected.visible.len());
                for (path, register) in expected.visible {
                    assert_eq!(actual[&path]["value"], json!(register.value));
                }
                assert_eq!(
                    state["inactive"],
                    serde_json::to_value(operations::inactive(&full, &aliases)).unwrap()
                );
            }
        }
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn single_transaction_merge_detects_visible_changes_and_external_db_writes_invalidate_cache() {
        let (root, account, op) = fixture();
        // Seed and warm the in-process stamp-verified cache.
        let initial = apply(&root, &account, json!({})).unwrap();
        assert_eq!(initial["operationCount"], 1);
        assert_eq!(operation_context(&root, &account).unwrap().len(), 1);

        // Idempotent re-mirror of an existing op must report no visible change.
        assert!(!merge_operations(&root, &account, std::slice::from_ref(&op)).unwrap());

        // Real native edit must report visible change and update view_fields/basis delta.
        let edit_op = json!({
            "kind": "workspace-operation-v1",
            "id": "native-edit-1",
            "actor": "mac",
            "counter": 10,
            "intent": "edit",
            "changes": [{
                "path": ["workspace", "one", "name"],
                "value": operations::value(&json!("updated-by-native"))
            }]
        });
        assert!(merge_operations(&root, &account, std::slice::from_ref(&edit_op)).unwrap());
        // Re-mirroring the same native edit is idempotent.
        assert!(!merge_operations(&root, &account, std::slice::from_ref(&edit_op)).unwrap());

        // Superseded older op must NOT report visible field change.
        let stale_op = json!({
            "kind": "workspace-operation-v1",
            "id": "stale-observe-1",
            "actor": "mac",
            "counter": 0,
            "intent": "observe",
            "changes": [{
                "path": ["workspace", "one", "name"],
                "value": operations::value(&json!("stale-value"))
            }]
        });
        assert!(!merge_operations(&root, &account, std::slice::from_ref(&stale_op)).unwrap());

        let after = apply(&root, &account, json!({})).unwrap();
        assert_eq!(
            after["layout"]["fields"]
                [operations::key(&["workspace".into(), "one".into(), "name".into()])]["value"],
            operations::value(&json!("updated-by-native"))
        );

        // Direct external SQLite modification must invalidate the in-process cache.
        let external_op = json!({
            "kind": "workspace-operation-v1",
            "id": "external-op-1",
            "actor": "other-proc",
            "counter": 20,
            "intent": "edit",
            "changes": [{
                "path": ["workspace", "two", "name"],
                "value": operations::value(&json!("External"))
            }]
        });
        {
            let (_dir, mut db) = open(&root, &account).unwrap();
            let tx = db
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .unwrap();
            let parsed = insert(&tx, &external_op, true).unwrap().unwrap();
            update_basis(&tx, &[parsed]).unwrap();
            tx.execute("UPDATE journal SET revision=revision+1", [])
                .unwrap();
            tx.commit().unwrap();
        }
        let ctx = operation_context(&root, &account).unwrap();
        assert!(ctx.iter().any(|o| o.id == "external-op-1"));
        fs::remove_dir_all(root).unwrap();
    }
}
