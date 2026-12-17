//! First-start migration, before opening writable services. No record-level merge:
//! moving the original inode preserves DB/key pairs, live PTYs and Unix sockets.
//!
//! Cross-target regression checks (Android requires the NDK C compiler/linker):
//! `./build.sh -- cargo build --locked --release --target aarch64-linux-android -p texo-storage`
//! `./build.sh -- cargo build --locked --release --target aarch64-apple-darwin -p texo-storage`
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::os::fd::AsRawFd;
use std::os::unix::{
    fs::{FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt, symlink},
    net::UnixStream,
};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Write},
    path::{Path, PathBuf},
};

// INSTALL_SCAFFOLD is deliberately fail-closed. These paths come from
// tool/install-core.sh (mkdir releases/bin, current symlink, core-install).
// Keep the contract test in sync when that installer changes. No business path
// (run, state, account, keys, settings, etc.) is allowed here.
const INSTALL_SCAFFOLD: &[&str] = &["bin", "releases", "current", "core-install"];

pub fn prepare_environment() -> Result<Option<PathBuf>> {
    let Some(home) = std::env::var_os("HOME").filter(|s| !s.is_empty()) else {
        return Ok(None);
    };
    let home = PathBuf::from(home);
    let selected = std::env::var_os("TEXO_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join(".texo"));
    prepare(&home, &selected)
}

pub fn prepare(home: &Path, selected: &Path) -> Result<Option<PathBuf>> {
    migrate(home, selected, &mut || Ok(()))
}

fn exists(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok()
}
fn owned_dir(path: &Path) -> Result<()> {
    let m = fs::symlink_metadata(path)?;
    ensure!(
        m.is_dir() && m.uid() == unsafe { libc::geteuid() },
        "Data root is not a real directory owned by the current user: {}",
        path.display()
    );
    Ok(())
}
fn private_dir(path: &Path) -> Result<()> {
    if !exists(path) {
        fs::DirBuilder::new().mode(0o700).create(path)?;
    }
    owned_dir(path)
}
use std::os::unix::fs::DirBuilderExt;
fn sync_dir(path: &Path) -> Result<()> {
    File::open(path)?.sync_all()?;
    Ok(())
}
fn save(path: &Path, value: &Value) -> Result<()> {
    let temp = path.with_extension("next");
    let mut f = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temp)?;
    f.write_all(&serde_json::to_vec(value)?)?;
    f.sync_all()?;
    fs::rename(&temp, path)?;
    sync_dir(path.parent().unwrap())
}
struct MigrationLock(File);

impl Drop for MigrationLock {
    fn drop(&mut self) {
        // A concurrently spawned child can still hold this open file description
        // until exec. Release ownership as soon as the migration scope ends.
        unsafe { libc::flock(self.0.as_raw_fd(), libc::LOCK_UN) };
    }
}

fn lock(path: &Path) -> Result<MigrationLock> {
    let f = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .mode(0o600)
        .open(path)?;
    ensure!(
        f.metadata()?.is_file() && f.metadata()?.uid() == unsafe { libc::geteuid() },
        "Migration lock is not owned by the current user"
    );
    ensure!(
        unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0,
        "A process is still writing to the legacy data root or another migration is running; quit the old App/Core normally and retry: {}",
        path.display()
    );
    Ok(MigrationLock(f))
}

fn migrate(
    home: &Path,
    target: &Path,
    step: &mut dyn FnMut() -> Result<()>,
) -> Result<Option<PathBuf>> {
    let (old_name, new_name, core) = if target == home.join(".texo") {
        (".ctx", ".texo", false)
    } else if target == home.join(".texo-core") {
        (".ctx-core", ".texo-core", true)
    } else {
        return Ok(None);
    };
    let legacy = home.join(old_name);
    let journal = home.join(format!("{new_name}-migration.json"));
    // Normal starts have no writes, no scans and no migration locks.
    if !exists(&journal) && !exists(&legacy) {
        return Ok(None);
    }
    if !exists(&journal) && fs::read_link(&legacy).ok().as_deref() == Some(Path::new(new_name)) {
        owned_dir(target)?;
        return Ok(None);
    }
    let _migration_lock = lock(&home.join(format!("{new_name}-migration.lock")))?;
    if exists(&journal) {
        recover(&journal)?;
    } else if exists(&journal.with_extension("next")) {
        // No published journal means no rename could have started.
        let pending = journal.with_extension("next");
        let m = fs::symlink_metadata(&pending)?;
        ensure!(
            m.is_file() && m.uid() == unsafe { libc::geteuid() },
            "Migration staging journal identity mismatch"
        );
        fs::remove_file(pending)?;
    }
    if !exists(&legacy) {
        return Ok(None);
    }
    if fs::read_link(&legacy).ok().as_deref() == Some(Path::new(new_name)) {
        owned_dir(target)?;
        return Ok(None);
    }
    owned_dir(&legacy)?;
    if fs::read_dir(&legacy)?.next().is_none() {
        return Ok(None);
    }
    let installation = if exists(target) {
        owned_dir(target)?;
        let names: Vec<_> = fs::read_dir(target)?
            .map(|e| e.map(|e| e.file_name()))
            .collect::<std::io::Result<_>>()?;
        if !names.is_empty() {
            ensure!(
                core && names
                    .iter()
                    .all(|n| INSTALL_SCAFFOLD.iter().any(|s| n == s))
                    && valid_install(target)?,
                "New data root {} already contains data; it will not automatically merge with legacy root {}. Quit both programs, make backups, and review the migration manually.",
                target.display(),
                legacy.display()
            );
            true
        } else {
            false
        }
    } else {
        false
    };
    // Hold old writer locks through backup, move and compatibility activation.
    // Session-hosts may stay alive: their sockets and all late writes move with
    // the original directory. No kill, SQLite checkpoint or source DB write.
    if exists(&legacy.join("run")) {
        owned_dir(&legacy.join("run"))?;
    }
    let mut writer_locks = Vec::new();
    for name in [
        "broker",
        "layout-host",
        "business-host-host",
        "browser-account-host",
        "browser-vault",
    ] {
        let path = legacy.join(format!("run/{name}.lock"));
        if exists(&path) {
            writer_locks.push(lock(&path)?);
        }
    }
    for name in ["broker", "layout", "business-host", "browser-account"] {
        ensure!(
            UnixStream::connect(legacy.join(format!("run/{name}.sock"))).is_err(),
            "Old App/Core is still running ({name}); quit it normally and retry. Legacy data is unchanged"
        );
    }
    let backups = home.join(".texo-migration-backups");
    private_dir(&backups)?;
    let transaction = backups.join(format!(
        "{}-{}-{}",
        new_name.trim_start_matches('.'),
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)?
            .as_nanos()
    ));
    private_dir(&transaction)?;
    let result = (|| -> Result<()> {
        copy_tree(&legacy, &transaction.join("legacy"))?;
        verify_databases(&transaction.join("legacy"))?;
        if installation {
            copy_tree(target, &transaction.join("installation"))?;
        }
        step()?; // backup/validation failure never touches the source
        let identity = fs::metadata(&legacy)?;
        let mut state = json!({"version":1,"target":target,"legacy":legacy,"backup":transaction,
            "dev":identity.dev(),"ino":identity.ino(),"moves":[],"committed":false});
        save(&journal, &state)?;
        if exists(target) {
            move_logged(
                target,
                &transaction.join("new-root"),
                &journal,
                &mut state,
                step,
            )?;
        }
        move_logged(&legacy, target, &journal, &mut state, step)?;
        if installation {
            private_dir(&transaction.join("displaced"))?;
            overlay(
                &transaction.join("new-root"),
                target,
                &transaction.join("displaced"),
                &journal,
                &mut state,
                step,
            )?;
            ensure!(
                install_identity(target, false)?,
                "Core installation identity verification failed after migration"
            );
        }
        symlink(new_name, transaction.join("compat"))?;
        move_logged(
            &transaction.join("compat"),
            &legacy,
            &journal,
            &mut state,
            step,
        )?;
        ensure!(
            fs::metadata(&legacy)?.ino() == identity.ino(),
            "Compatibility entry point identity verification failed"
        );
        state["committed"] = json!(true);
        save(&journal, &state)?;
        fs::remove_file(&journal)?;
        sync_dir(home)?;
        Ok(())
    })();
    if let Err(error) = result {
        if exists(&journal) {
            recover(&journal).context("Migration rollback incomplete; journal and full backup retained. Startup stopped")?;
        }
        bail!(
            "Legacy data root migration failed; legacy root retained. Backup {}: {error:#}",
            transaction.display()
        );
    }
    Ok(Some(transaction))
}

fn valid_install(root: &Path) -> Result<bool> {
    install_identity(root, true)
}
fn install_identity(root: &Path, scaffold: bool) -> Result<bool> {
    // Check through a nonblocking, no-follow descriptor: a forged FIFO must
    // never hang startup, and a symlink must not import an external marker.
    let marker = root.join("core-install");
    let Ok(before) = fs::symlink_metadata(&marker) else {
        return Ok(false);
    };
    if !before.is_file() || before.len() != b"texo-core/v1\n".len() as u64 {
        return Ok(false);
    }
    let Ok(file) = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC)
        .open(&marker)
    else {
        return Ok(false);
    };
    let held = file.metadata()?;
    if !held.is_file() || held.dev() != before.dev() || held.ino() != before.ino() {
        return Ok(false);
    }
    let mut bytes = Vec::with_capacity(14);
    file.take(14).read_to_end(&mut bytes)?;
    if bytes != b"texo-core/v1\n" {
        return Ok(false);
    }
    for name in ["bin", "releases"] {
        if !fs::symlink_metadata(root.join(name)).is_ok_and(|m| m.is_dir()) {
            return Ok(false);
        }
    }
    if !fs::symlink_metadata(root.join("bin/texo")).is_ok_and(|m| m.is_file()) {
        return Ok(false);
    }
    if scaffold {
        for entry in fs::read_dir(root.join("bin"))? {
            let e = entry?;
            if e.file_name() != "texo" || !e.file_type()?.is_file() {
                return Ok(false);
            }
        }
        for entry in fs::read_dir(root.join("releases"))? {
            let e = entry?;
            if !e.file_type()?.is_dir() {
                return Ok(false);
            }
            for tool in fs::read_dir(e.path())? {
                let t = tool?;
                if !["texo", "texo-netd", "texo-network-licenses.tar.gz"]
                    .iter()
                    .any(|s| t.file_name() == *s)
                    || !t.file_type()?.is_file()
                {
                    return Ok(false);
                }
            }
        }
    }
    let Ok(current) = fs::read_link(root.join("current")) else {
        return Ok(false);
    };
    let parts: Vec<_> = current.components().collect();
    Ok(parts.len() == 2
        && parts[0].as_os_str() == "releases"
        && matches!(parts[1], std::path::Component::Normal(_))
        && root.join(current).is_dir())
}

// Persist intent before every rename. Recovery reverses only moves that actually
// happened, including interruption between rename and its following fsync.
fn move_logged(
    from: &Path,
    to: &Path,
    journal: &Path,
    state: &mut Value,
    step: &mut dyn FnMut() -> Result<()>,
) -> Result<()> {
    ensure!(!exists(to), "Migration target collision: {}", to.display());
    state["moves"].as_array_mut().unwrap().push({
        let m = fs::symlink_metadata(from)?;
        json!([from, to, m.dev(), m.ino()])
    });
    save(journal, state)?;
    rename_exclusive(from, to)?;
    sync_dir(from.parent().unwrap())?;
    sync_dir(to.parent().unwrap())?;
    step()
}
fn rename_exclusive(from: &Path, to: &Path) -> Result<()> {
    use std::{ffi::CString, os::unix::ffi::OsStrExt};
    let from = CString::new(from.as_os_str().as_bytes())?;
    let to = CString::new(to.as_os_str().as_bytes())?;
    #[cfg(target_os = "macos")]
    let status = unsafe {
        libc::renameatx_np(
            libc::AT_FDCWD,
            from.as_ptr(),
            libc::AT_FDCWD,
            to.as_ptr(),
            libc::RENAME_EXCL,
        )
    };
    // Linux calls the syscall itself: the musl that zig bundles for the
    // cross-compiled Core package has no `renameat2` wrapper, so linking the
    // libc function fails there. The kernel call is the same everywhere.
    #[cfg(target_os = "linux")]
    let status = unsafe {
        libc::syscall(
            libc::SYS_renameat2,
            libc::AT_FDCWD,
            from.as_ptr(),
            libc::AT_FDCWD,
            to.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    #[cfg(target_os = "android")]
    let status = unsafe {
        libc::renameat2(
            libc::AT_FDCWD,
            from.as_ptr(),
            libc::AT_FDCWD,
            to.as_ptr(),
            libc::RENAME_NOREPLACE as libc::c_uint,
        )
    };
    ensure!(
        status == 0,
        "Atomic migration move failed: {}",
        std::io::Error::last_os_error()
    );
    Ok(())
}
fn recover(journal: &Path) -> Result<()> {
    // An interrupted save can leave an unpublished intent file. The published
    // journal always describes all renames that could have occurred.
    let next = journal.with_extension("next");
    if exists(&next) {
        fs::remove_file(&next)?;
    }
    let state: Value = serde_json::from_slice(&fs::read(journal)?)?;
    ensure!(
        state["version"] == 1,
        "Unsupported migration recovery journal; retain the journal and legacy root"
    );
    if state["committed"] != true {
        for op in state["moves"]
            .as_array()
            .context("Corrupt migration recovery journal")?
            .iter()
            .rev()
        {
            let from = Path::new(op[0].as_str().context("Corrupt migration source path")?);
            let to = Path::new(op[1].as_str().context("Corrupt migration target path")?);
            let present = if exists(from) { from } else { to };
            let identity = fs::symlink_metadata(present)?;
            ensure!(
                op[2].as_u64() == Some(identity.dev()) && op[3].as_u64() == Some(identity.ino()),
                "Migration recovery path identity changed; automatic recovery stopped: {}",
                present.display()
            );
            if !exists(from) && exists(to) {
                rename_exclusive(to, from)?;
                sync_dir(from.parent().unwrap())?;
                sync_dir(to.parent().unwrap())?;
            } else {
                ensure!(
                    exists(from) && !exists(to),
                    "Migration recovery path changed externally; automatic recovery stopped"
                );
            }
        }
    }
    fs::remove_file(journal)?;
    sync_dir(journal.parent().unwrap())
}
fn overlay(
    source: &Path,
    target: &Path,
    displaced: &Path,
    journal: &Path,
    state: &mut Value,
    step: &mut dyn FnMut() -> Result<()>,
) -> Result<()> {
    for entry in fs::read_dir(source)? {
        let entry = entry?;
        let name = entry.file_name();
        let from = entry.path();
        let to = target.join(&name);
        let saved = displaced.join(&name);
        if exists(&to) && entry.file_type()?.is_dir() && fs::symlink_metadata(&to)?.is_dir() {
            private_dir(&saved)?;
            overlay(&from, &to, &saved, journal, state, step)?;
        } else {
            if exists(&to) {
                move_logged(&to, &saved, journal, state, step)?;
            }
            move_logged(&from, &to, journal, state, step)?;
        }
    }
    Ok(())
}

fn copy_tree(from: &Path, to: &Path) -> Result<()> {
    let m = fs::symlink_metadata(from)?;
    let kind = m.file_type();
    if kind.is_symlink() {
        symlink(fs::read_link(from)?, to)?;
    } else if kind.is_dir() {
        private_dir(to)?;
        for entry in fs::read_dir(from)? {
            let e = entry?;
            copy_tree(&e.path(), &to.join(e.file_name()))?;
        }
        fs::set_permissions(to, fs::Permissions::from_mode(m.mode() & 0o777))?;
        ensure_source_stable(from, &m)?;
        File::open(to)?.set_modified(m.modified()?)?;
        sync_dir(to)?;
    } else if kind.is_file() {
        // Streaming copy and independent digest verification; never buffer a
        // multi-GB transcript or browser profile in memory.
        let mut input = File::open(from)?;
        let mut output = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(m.mode() & 0o777)
            .open(to)?;
        let mut digest = Sha256::new();
        let mut buf = [0u8; 65536];
        loop {
            let n = input.read(&mut buf)?;
            if n == 0 {
                break;
            }
            output.write_all(&buf[..n])?;
            digest.update(&buf[..n]);
        }
        output.set_modified(m.modified()?)?;
        output.sync_all()?;
        ensure_source_stable(from, &m)?;
        let mut copied = File::open(to)?;
        let mut checked = Sha256::new();
        loop {
            let n = copied.read(&mut buf)?;
            if n == 0 {
                break;
            }
            checked.update(&buf[..n]);
        }
        ensure!(
            digest.finalize() == checked.finalize(),
            "Backup verification failed: {}",
            from.display()
        );
    } else if !kind.is_socket() {
        bail!("Backup does not support this file type: {}", from.display())
    }
    // Socket nodes cannot be copied. They are preserved in-place by moving the
    // original directory, never removed/rebound/recreated from a backup.
    Ok(())
}
fn ensure_source_stable(path: &Path, before: &fs::Metadata) -> Result<()> {
    let after = fs::symlink_metadata(path)?;
    ensure!(
        after.dev() == before.dev()
            && after.ino() == before.ino()
            && after.file_type() == before.file_type()
            && (!before.is_file() || after.len() == before.len())
            && after.modified()? == before.modified()?,
        "Legacy file or directory is still changing during backup; wait for the session to be saved, then retry: {}",
        path.display()
    );
    Ok(())
}

fn verify_databases(root: &Path) -> Result<()> {
    for entry in fs::read_dir(root)? {
        let entry = entry?;
        if entry.file_type()?.is_dir() {
            verify_databases(&entry.path())?;
        } else if entry.file_type()?.is_file()
            && entry.path().extension().is_some_and(|e| e == "sqlite3")
        {
            let db = rusqlite::Connection::open_with_flags(
                entry.path(),
                rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
            )?;
            let result: String = db.query_row("PRAGMA quick_check", [], |r| r.get(0))?;
            ensure!(
                result == "ok",
                "Backup SQLite verification failed: {}",
                entry.path().display()
            );
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::Connection;
    use std::fs;
    fn fixture() -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        let old = dir.path().join(".ctx");
        fs::create_dir(&old).unwrap();
        fs::write(old.join("machine-id"), b"original-machine").unwrap();
        fs::write(old.join("web-vault.key"), [7u8; 32]).unwrap();
        fs::create_dir(old.join("snapshots")).unwrap();
        fs::write(old.join("snapshots/session.enc"), b"encrypted-snapshot").unwrap();
        let db = Connection::open(old.join("state.sqlite3")).unwrap();
        db.execute_batch("PRAGMA journal_mode=WAL;CREATE TABLE sessions(id TEXT, cipher BLOB);INSERT INTO sessions VALUES('original-session',X'112233');").unwrap();
        dir
    }
    #[test]
    fn first_start_preserves_database_key_snapshot_and_compatibility() {
        let d = fixture();
        let h = d.path();
        let target = h.join(".texo");
        let backup = prepare(h, &target)
            .unwrap()
            .expect("must migrate legacy root");
        assert!(backup.join("legacy/state.sqlite3").is_file());
        assert_eq!(
            fs::read_link(h.join(".ctx")).unwrap(),
            PathBuf::from(".texo")
        );
        assert_eq!(
            fs::read(target.join("machine-id")).unwrap(),
            b"original-machine"
        );
        assert_eq!(fs::read(target.join("web-vault.key")).unwrap(), [7u8; 32]);
        assert_eq!(
            fs::read(target.join("snapshots/session.enc")).unwrap(),
            b"encrypted-snapshot"
        );
        let db = Connection::open(target.join("state.sqlite3")).unwrap();
        let row: (String, Vec<u8>) = db
            .query_row("SELECT id,cipher FROM sessions", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .unwrap();
        assert_eq!(row, ("original-session".into(), vec![0x11, 0x22, 0x33]));
        assert!(prepare(h, &target).unwrap().is_none());
    }
    #[test]
    fn populated_new_root_is_not_merged() {
        let d = fixture();
        let h = d.path();
        let target = h.join(".texo");
        fs::create_dir(&target).unwrap();
        fs::write(target.join("settings.json"), b"{}").unwrap();
        let e = prepare(h, &target).unwrap_err().to_string();
        assert!(e.contains("will not automatically merge"), "{e}");
        assert!(h.join(".ctx/state.sqlite3").is_file());
        assert!(!target.join("state.sqlite3").exists());
    }
    #[test]
    fn unrelated_explicit_home_is_untouched() {
        let d = fixture();
        let h = d.path();
        let target = h.join("custom");
        assert!(prepare(h, &target).unwrap().is_none());
        assert!(!target.exists());
    }
}

#[cfg(test)]
mod safety_tests {
    use super::*;
    fn legacy(home: &Path, name: &str) {
        fs::create_dir(home.join(name)).unwrap();
        fs::write(home.join(name).join("state.json"), b"original-sessions").unwrap();
        fs::create_dir(home.join(name).join("run")).unwrap();
    }
    fn install(target: &Path) {
        fs::create_dir_all(target.join("bin")).unwrap();
        fs::create_dir_all(target.join("releases/new")).unwrap();
        fs::write(target.join("bin/texo"), b"new-wrapper").unwrap();
        fs::write(target.join("releases/new/texo"), b"new-binary").unwrap();
        fs::write(target.join("core-install"), b"texo-core/v1\n").unwrap();
        symlink("releases/new", target.join("current")).unwrap();
    }
    #[test]
    fn all_rename_failure_points_restore_old_root_and_new_installation() {
        for fail in 1..=12 {
            let d = tempfile::tempdir().unwrap();
            let h = d.path();
            legacy(h, ".ctx-core");
            let target = h.join(".texo-core");
            install(&target);
            fs::create_dir_all(h.join(".ctx-core/bin")).unwrap();
            fs::write(h.join(".ctx-core/bin/ctx"), b"old-wrapper").unwrap();
            fs::write(h.join(".ctx-core/core-install"), b"ctx-core/v1\n").unwrap();
            let mut step = 0;
            let result = migrate(h, &target, &mut || {
                step += 1;
                if step == fail {
                    bail!("injected disk failure")
                }
                Ok(())
            });
            if fail <= step {
                let error = result.unwrap_err().to_string();
                assert!(error.contains("legacy root retained"), "{error}");
                assert_eq!(
                    fs::read(h.join(".ctx-core/state.json")).unwrap(),
                    b"original-sessions"
                );
                assert_eq!(
                    fs::read(h.join(".ctx-core/core-install")).unwrap(),
                    b"ctx-core/v1\n"
                );
                assert!(valid_install(&target).unwrap());
                assert!(!target.join("state.json").exists());
                assert!(!h.join(".ctx-core").is_symlink());
                // Retry after a failed operation succeeds without using partial data.
                assert!(prepare(h, &target).unwrap().is_some());
            } else {
                assert!(result.unwrap().is_some());
            }
        }
    }
    #[test]
    fn core_keeps_new_install_and_old_data_paths() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        legacy(h, ".ctx-core");
        let target = h.join(".texo-core");
        install(&target);
        fs::create_dir_all(h.join(".ctx-core/bin")).unwrap();
        fs::write(h.join(".ctx-core/bin/ctx"), b"old-hook").unwrap();
        prepare(h, &target).unwrap();
        assert!(install_identity(&target, false).unwrap());
        assert_eq!(fs::read(target.join("bin/ctx")).unwrap(), b"old-hook");
        assert_eq!(
            fs::read(target.join("current/texo")).unwrap(),
            b"new-binary"
        );
        assert_eq!(
            fs::read(h.join(".ctx-core/state.json")).unwrap(),
            b"original-sessions"
        );
        assert_eq!(
            fs::read_link(h.join(".ctx-core")).unwrap(),
            PathBuf::from(".texo-core")
        );
    }
    #[test]
    fn unknown_scaffold_file_is_business_data() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        legacy(h, ".ctx-core");
        let target = h.join(".texo-core");
        install(&target);
        fs::write(target.join("unknown"), b"must preserve").unwrap();
        assert!(
            prepare(h, &target)
                .unwrap_err()
                .to_string()
                .contains("will not automatically merge")
        );
        assert_eq!(fs::read(target.join("unknown")).unwrap(), b"must preserve");
        assert!(!target.join("state.json").exists());
    }
    #[test]
    fn migration_lock_ends_with_its_owner_even_with_a_duplicated_descriptor() {
        let d = tempfile::tempdir().unwrap();
        let path = d.path().join(".texo-core-migration.lock");
        let owner = lock(&path).unwrap();
        // A fork before exec retains the same open file description as a dup.
        let _inherited = owner.0.try_clone().unwrap();
        assert!(lock(&path).is_err());
        drop(owner);
        let _retry = lock(&path).unwrap();
    }
    #[test]
    fn occupied_writer_lock_and_live_broker_refuse_migration() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        legacy(h, ".ctx");
        let held = lock(&h.join(".ctx/run/broker.lock")).unwrap();
        assert!(prepare(h, &h.join(".texo")).is_err());
        drop(held);
        let _socket =
            std::os::unix::net::UnixListener::bind(h.join(".ctx/run/broker.sock")).unwrap();
        assert!(prepare(h, &h.join(".texo")).is_err());
        assert!(!h.join(".texo").exists());
    }
    #[test]
    fn live_session_socket_survives_move_at_both_paths() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        legacy(h, ".ctx");
        let _socket =
            std::os::unix::net::UnixListener::bind(h.join(".ctx/run/session.sock")).unwrap();
        let inode = fs::metadata(h.join(".ctx")).unwrap().ino();
        prepare(h, &h.join(".texo")).unwrap();
        assert_eq!(fs::metadata(h.join(".texo")).unwrap().ino(), inode);
        assert!(UnixStream::connect(h.join(".ctx/run/session.sock")).is_ok());
        assert!(UnixStream::connect(h.join(".texo/run/session.sock")).is_ok());
    }
    #[test]
    fn link_loop_and_target_link_never_shadow_data() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        symlink(".texo", h.join(".ctx")).unwrap();
        symlink(".ctx", h.join(".texo")).unwrap();
        assert!(prepare(h, &h.join(".texo")).is_err());
        fs::remove_file(h.join(".ctx")).unwrap();
        fs::remove_file(h.join(".texo")).unwrap();
        legacy(h, ".ctx");
        symlink(".ctx", h.join(".texo")).unwrap();
        assert!(prepare(h, &h.join(".texo")).is_err());
        assert_eq!(
            fs::read(h.join(".ctx/state.json")).unwrap(),
            b"original-sessions"
        );
    }
    #[test]
    fn corrupt_database_and_unsupported_file_leave_legacy_untouched() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        legacy(h, ".ctx");
        fs::write(h.join(".ctx/state.sqlite3"), b"corrupt-db").unwrap();
        assert!(
            prepare(h, &h.join(".texo"))
                .unwrap_err()
                .to_string()
                .contains("legacy root retained")
        );
        assert_eq!(
            fs::read(h.join(".ctx/state.sqlite3")).unwrap(),
            b"corrupt-db"
        );
        assert!(!h.join(".texo").exists());
    }
    #[test]
    fn interrupted_rename_is_rolled_back_before_retry() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        legacy(h, ".ctx");
        let target = h.join(".texo");
        let old = h.join(".ctx");
        let journal = h.join(".texo-migration.json");
        save(
            &journal,
            &json!({"version":1,"moves":[[old,target,fs::metadata(&old).unwrap().dev(),fs::metadata(&old).unwrap().ino()]],"committed":false}),
        )
        .unwrap();
        fs::rename(&old, &target).unwrap();
        assert!(prepare(h, &target).unwrap().is_some());
        assert_eq!(
            fs::read(h.join(".ctx/state.json")).unwrap(),
            b"original-sessions"
        );
    }
    #[test]
    fn installer_scaffold_contract_is_derived_from_source() {
        let source = include_str!("../../../tool/install-core.sh");
        let mut roots = std::collections::BTreeSet::new();
        for part in source.split("$DEST/").skip(1) {
            let name: String = part
                .chars()
                .take_while(|c| c.is_ascii_alphanumeric() || "-._".contains(*c))
                .collect();
            roots.insert(name);
        }
        let expected: std::collections::BTreeSet<_> = [
            "bin",
            "releases",
            "current",
            "core-install",
            ".install-lock",
            ".current-next",
            "web-vault.key",
            "web-credentials.json",
            "web-credentials.sqlite3",
            "web-credentials.sqlite3.migrated",
        ]
        .map(String::from)
        .into();
        assert_eq!(
            roots, expected,
            "Review new install-core.sh paths before allowing scaffold migration"
        );
        for path in INSTALL_SCAFFOLD {
            assert!(roots.contains(*path));
        }
    }
}

#[cfg(test)]
mod crash_tests {
    use super::*;
    #[test]
    fn process_exit_during_migration_recovers_original_data() {
        const TEST: &str =
            "root_migration::crash_tests::process_exit_during_migration_recovers_original_data";
        if let Ok(home) = std::env::var("TEXO_TEST_MIGRATION_CRASH_HOME") {
            let home = Path::new(&home);
            let fail: usize = std::env::var("TEXO_TEST_MIGRATION_CRASH_STEP")
                .unwrap()
                .parse()
                .unwrap();
            let mut calls = 0;
            migrate(home, &home.join(".texo"), &mut || {
                calls += 1;
                if calls == fail {
                    std::process::exit(83)
                }
                Ok(())
            })
            .unwrap();
            return;
        }
        for step in 1..=3 {
            let d = tempfile::tempdir().unwrap();
            let h = d.path();
            fs::create_dir(h.join(".ctx")).unwrap();
            fs::write(h.join(".ctx/machine-id"), b"original-machine").unwrap();
            let status = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", TEST, "--nocapture"])
                .env("TEXO_TEST_MIGRATION_CRASH_HOME", h)
                .env("TEXO_TEST_MIGRATION_CRASH_STEP", step.to_string())
                .status()
                .unwrap();
            assert_eq!(status.code(), Some(83));
            prepare(h, &h.join(".texo")).unwrap();
            assert_eq!(
                fs::read(h.join(".ctx/machine-id")).unwrap(),
                b"original-machine"
            );
            assert_eq!(
                fs::read(h.join(".texo/machine-id")).unwrap(),
                b"original-machine"
            );
        }
    }
}

#[cfg(test)]
mod encrypted_tests {
    use super::*;
    #[test]
    fn wal_records_and_real_aead_snapshots_decrypt_after_migration_and_in_backup() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        let old = h.join(".ctx");
        fs::create_dir(&old).unwrap();
        fs::create_dir(old.join("snapshots")).unwrap();
        let key = [42u8; 32];
        let plain = b"original agent conversation";
        let aad = b"session-original";
        let encrypted = texo_crypto::aes_gcm_seal(&key, plain, aad).unwrap();
        fs::write(old.join("web-vault.key"), key).unwrap();
        fs::write(old.join("snapshots/original.enc"), &encrypted).unwrap();
        let db = rusqlite::Connection::open(old.join("web-credentials.sqlite3")).unwrap();
        db.execute_batch("PRAGMA journal_mode=WAL;PRAGMA wal_autocheckpoint=0;CREATE TABLE entries(id TEXT,body BLOB)").unwrap();
        db.execute("INSERT INTO entries VALUES('original',?1)", [&encrypted])
            .unwrap();
        assert!(
            fs::metadata(old.join("web-credentials.sqlite3-wal"))
                .unwrap()
                .len()
                > 0
        );
        let target = h.join(".texo");
        let backup = prepare(h, &target).unwrap().unwrap();
        for root in [target, backup.join("legacy")] {
            let copied_key = fs::read(root.join("web-vault.key")).unwrap();
            let db = rusqlite::Connection::open(root.join("web-credentials.sqlite3")).unwrap();
            let body: Vec<u8> = db
                .query_row("SELECT body FROM entries WHERE id='original'", [], |r| {
                    r.get(0)
                })
                .unwrap();
            assert_eq!(
                &*texo_crypto::aes_gcm_open(&copied_key, &body, aad).unwrap(),
                plain
            );
            let snapshot = fs::read(root.join("snapshots/original.enc")).unwrap();
            assert_eq!(
                &*texo_crypto::aes_gcm_open(&copied_key, &snapshot, aad).unwrap(),
                plain
            );
        }
    }
}

#[cfg(test)]
mod identity_tests {
    use super::*;
    #[test]
    fn recovery_never_moves_a_replaced_directory_into_legacy() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        let old = h.join(".ctx");
        let target = h.join(".texo");
        fs::create_dir(&old).unwrap();
        let m = fs::metadata(&old).unwrap();
        let journal = h.join(".texo-migration.json");
        save(
            &journal,
            &json!({"version":1,"moves":[[old,target,m.dev(),m.ino()]],"committed":false}),
        )
        .unwrap();
        fs::rename(&old, h.join("retained-original")).unwrap();
        fs::create_dir(&target).unwrap();
        fs::write(target.join("unrelated"), b"preserve").unwrap();
        assert!(
            prepare(h, &target)
                .unwrap_err()
                .to_string()
                .contains("identity changed")
        );
        assert_eq!(fs::read(target.join("unrelated")).unwrap(), b"preserve");
        assert!(h.join("retained-original").is_dir());
        assert!(journal.exists());
        assert!(!old.exists());
    }
}

#[cfg(test)]
mod marker_tests {
    use super::*;
    #[test]
    fn installation_marker_symlink_is_rejected_without_reading_target() {
        let d = tempfile::tempdir().unwrap();
        let h = d.path();
        let target = h.join(".texo-core");
        fs::create_dir_all(target.join("bin")).unwrap();
        fs::create_dir_all(target.join("releases/new")).unwrap();
        fs::write(target.join("bin/texo"), b"wrapper").unwrap();
        fs::write(target.join("releases/new/texo"), b"binary").unwrap();
        symlink("releases/new", target.join("current")).unwrap();
        fs::write(h.join("other-marker"), b"texo-core/v1\n").unwrap();
        symlink("../other-marker", target.join("core-install")).unwrap();
        assert!(!valid_install(&target).unwrap());
        fs::remove_file(target.join("core-install")).unwrap();
        use std::{ffi::CString, os::unix::ffi::OsStrExt};
        let name = CString::new(target.join("core-install").as_os_str().as_bytes()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
        assert!(!valid_install(&target).unwrap());
    }
}

#[cfg(test)]
mod writer_tests {
    use super::*;
    #[test]
    fn a_session_append_or_new_file_invalidates_the_backup_snapshot() {
        let d = tempfile::tempdir().unwrap();
        let root = d.path();
        let log = root.join("session.log");
        fs::write(&log, b"before").unwrap();
        let before = fs::metadata(&log).unwrap();
        OpenOptions::new()
            .append(true)
            .open(&log)
            .unwrap()
            .write_all(b"agent output")
            .unwrap();
        assert!(
            ensure_source_stable(&log, &before)
                .unwrap_err()
                .to_string()
                .contains("wait for the session to be saved")
        );
        assert_eq!(fs::read(&log).unwrap(), b"beforeagent output");
        let directory = fs::metadata(root).unwrap();
        fs::write(root.join("new-snapshot.enc"), b"snapshot").unwrap();
        assert!(ensure_source_stable(root, &directory).is_err());
    }
}
