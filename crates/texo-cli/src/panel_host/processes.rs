//! Owned upstream process groups survive an exec, never a deliberate close.
//! A short-lived exec gate prevents a host crash between spawn and durable
//! registration from leaving an unrecorded upstream running user work.
use std::ffi::{OsStr, OsString};
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock, atomic::{AtomicBool, Ordering}};
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use tokio::process::{Child, Command};

const GATE: &str = "TEXO_PANEL_EXEC_GATE";
const PARENT: &str = "TEXO_PANEL_EXEC_PARENT";
static SCOPE: OnceLock<Scope> = OnceLock::new();
struct Scope {
    path: PathBuf,
    groups: Mutex<Vec<Owned>>,
    stopping: AtomicBool,
    leased: AtomicBool,
    lease: Mutex<Option<std::fs::File>>,
    resource: Mutex<Option<String>>,
    cleanup: tokio::sync::Mutex<()>,
}
#[derive(Clone, Serialize, Deserialize)]
struct Owned {
    pid: u32,
    start: String,
    resource: String,
    #[cfg(target_os = "macos")]
    #[serde(default, skip_serializing_if = "Option::is_none")]
    boot_id: Option<String>,
}

pub fn enable_process_scope(dir: &Path) -> Result<()> {
    SCOPE.set(Scope { path: dir.join("host-processes.json"), groups: Mutex::new(vec![]),
        stopping: AtomicBool::new(false), leased: AtomicBool::new(false), lease: Mutex::new(None), resource: Mutex::new(None), cleanup: tokio::sync::Mutex::new(()) })
        .map_err(|_| anyhow::anyhow!("only one conversation belongs to a session host"))
}

/// A broker-owned host has exited. Retire only its recorded upstream groups,
/// under the same execution lease, without opening a conversation runtime.
pub async fn retire_session(dir: &Path) -> Result<()> {
    enable_process_scope(dir)?;
    use std::os::unix::fs::OpenOptionsExt;
    let lease = std::fs::OpenOptions::new().create(true).truncate(false).read(true).write(true)
        .mode(0o600).open(dir.join("runtime.lock"))?;
    lease.try_lock().context("Original session execution process is still running; leaving its processes untouched")?;
    recover_processes(&lease).await
}

pub(crate) fn command(program: impl AsRef<OsStr>) -> Command {
    if let Some(scope) = SCOPE.get() {
        let gate = scope.path.with_file_name(format!(".exec-gate-{}-{:016x}", std::process::id(), rand::random::<u64>()));
        let mut cmd = Command::new(std::env::current_exe().expect("running session host"));
        cmd.args(["__session-host", "--panel-child"]).arg(program).env(GATE, gate).env(PARENT, std::process::id().to_string());
        cmd
    } else { Command::new(program) }
}

pub(crate) fn spawn(command: &mut Command) -> io::Result<Child> {
    let Some(scope) = SCOPE.get() else { return command.spawn(); };
    // Serialize shutdown against the entire spawn/register/release transaction.
    let mut groups = scope.groups.lock().unwrap_or_else(|e| e.into_inner());
    if scope.stopping.load(Ordering::SeqCst) { return Err(io::Error::other("session host is stopping")); }
    let gate = command.as_std().get_envs().find(|(key, _)| *key == GATE)
        .and_then(|(_, value)| value).map(PathBuf::from)
        .ok_or_else(|| io::Error::other("hosted upstream requires an exec gate"))?;
    command.process_group(0);
    let mut child = command.spawn()?;
    let registered = (|| -> Result<()> {
        let pid = child.id().context("upstream exited before registration")?;
        let start = process_start(pid).context("cannot verify upstream process identity")?;
        let resource = verify_resource(scope)?;
        groups.push(Owned {
            pid,
            start,
            resource,
            #[cfg(target_os = "macos")]
            boot_id: macos_boot_id().map(str::to_owned),
        });
        persist(&scope.path, &groups)?;
        // Publish only after the ownership record is durable. The helper still
        // has the final upstream PID and original stdin/stdout file descriptors.
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let pending = gate.with_extension("ready");
        let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&pending)?;
        write!(file, "{pid}")?;
        file.sync_all()?;
        std::fs::rename(pending, &gate)?;
        Ok(())
    })();
    if let Err(error) = registered {
        let _ = child.start_kill();
        let _ = std::fs::remove_file(gate);
        return Err(io::Error::other(format!("upstream registration failed: {error:#}")));
    }
    Ok(child)
}

/// Called by texo-session before any runtime threads exist. This process execs
/// into the vendor, so it adds no persistent process or pipe forwarding layer.
pub fn exec_child(arguments: &[OsString]) -> Result<()> {
    use std::os::unix::process::CommandExt;
    let gate = PathBuf::from(std::env::var_os(GATE).context("missing exec gate")?);
    let parent: u32 = std::env::var(PARENT)?.parse()?;
    let (program, args) = arguments.split_first().context("missing upstream program")?;
    loop {
        // SAFETY: getppid has no pointers and is async-signal-safe.
        ensure!(unsafe { libc::getppid() } as u32 == parent, "upstream owner disappeared before exec");
        match std::fs::read_to_string(&gate) {
            Ok(value) if value == std::process::id().to_string() => break,
            Ok(_) => bail!("upstream exec gate identity differs"),
            Err(error) if error.kind() == io::ErrorKind::NotFound => std::thread::sleep(std::time::Duration::from_millis(5)),
            Err(error) => return Err(error.into()),
        }
    }
    std::fs::remove_file(gate)?;
    let error = std::process::Command::new(program).args(args)
        .env_remove(GATE).env_remove(PARENT).exec();
    Err(error.into())
}

fn persist(path: &Path, groups: &[Owned]) -> Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    use std::io::Write;
    let parent = path.parent().context("missing process scope directory")?;
    std::fs::create_dir_all(parent)?;
    let temp = path.with_extension(format!("{:016x}.tmp", rand::random::<u64>()));
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).mode(0o600).open(&temp)?;
    file.write_all(&serde_json::to_vec(groups)?)?;
    file.sync_all()?;
    std::fs::rename(&temp, path)?;
    std::fs::File::open(parent)?.sync_all()?;
    Ok(())
}

/// Runs only after EventLog has acquired the original kernel runtime lease.
pub(crate) async fn recover_processes(lease: &std::fs::File) -> Result<()> {
    let Some(scope) = SCOPE.get() else { return Ok(()); };
    // Keep the same open-file-description lease through upstream cleanup and
    // host exit, even after the adapter drops its EventLog.
    *scope.lease.lock().unwrap_or_else(|e| e.into_inner()) = Some(lease.try_clone()?);
    *scope.resource.lock().unwrap_or_else(|e| e.into_inner()) = Some(file_resource(&lease.metadata()?));
    let resource = verify_resource(scope)?;
    let records: Vec<Owned> = match std::fs::read(&scope.path) {
        Ok(bytes) => serde_json::from_slice(&bytes).context("upstream ownership record is damaged; refusing duplicate execution")?,
        Err(error) if error.kind() == io::ErrorKind::NotFound => vec![],
        Err(error) => return Err(error.into()),
    };
    #[cfg(target_os = "macos")]
    let records: Vec<_> = records
        .into_iter()
        .filter(|record| !from_previous_macos_boot(record, &resource))
        .collect();
    // Only ownership from this lock may authorize signalling a process group.
    ensure!(records.iter().all(|record| record.resource == resource), "upstream ownership belongs to another data resource");
    retire(&records).await?;
    verify_resource(scope)?;
    persist(&scope.path, &[])?;
    scope.leased.store(true, Ordering::SeqCst);
    Ok(())
}

#[cfg(target_os = "macos")]
fn from_previous_macos_boot(record: &Owned, resource: &str) -> bool {
    // Device numbers can change at boot. A different lock inode still denotes
    // another resource. Records discarded here never reach retire().
    let recorded_inode = record.resource.split_once(':').map(|(_, inode)| inode);
    let current_inode = resource.split_once(':').map(|(_, inode)| inode);
    if recorded_inode != current_inode || record.pid <= 1 || record.pid > i32::MAX as u32 {
        return false;
    }

    if let Some(recorded_boot) = &record.boot_id {
        return valid_boot_id(recorded_boot)
            && macos_boot_id().is_some_and(|boot| !boot.eq_ignore_ascii_case(recorded_boot));
    }

    // Legacy macOS receipts predate boot IDs. Require a birth before this boot
    // and an absent group before accepting a device-number-only mismatch.
    record.resource != resource
        && record
            .start
            .split_once(':')
            .is_some_and(|(seconds, micros)| {
                seconds.parse::<u64>().ok().is_some_and(|birth| {
                    birth > 0 && macos_boot_seconds().is_some_and(|boot| birth < boot)
                }) && micros.parse::<u32>().is_ok_and(|micros| micros < 1_000_000)
            })
        && !group_exists(record.pid)
}

#[cfg(target_os = "macos")]
fn valid_boot_id(boot_id: &str) -> bool {
    boot_id.len() == 36
        && boot_id.bytes().enumerate().all(|(i, byte)| match i {
            8 | 13 | 18 | 23 => byte == b'-',
            _ => byte.is_ascii_hexdigit(),
        })
}

#[cfg(target_os = "macos")]
fn macos_boot_id() -> Option<&'static str> {
    static BOOT_ID: OnceLock<Option<String>> = OnceLock::new();
    BOOT_ID
        .get_or_init(|| {
            let mut bytes = [0u8; 37];
            let mut len = bytes.len();
            // SAFETY: sysctl writes at most len bytes into the supplied buffer.
            let result = unsafe {
                libc::sysctlbyname(
                    c"kern.bootsessionuuid".as_ptr(),
                    bytes.as_mut_ptr().cast(),
                    &mut len,
                    std::ptr::null_mut(),
                    0,
                )
            };
            if result != 0 {
                return None;
            }
            let boot_id = std::ffi::CStr::from_bytes_with_nul(bytes.get(..len)?)
                .ok()?
                .to_str()
                .ok()?;
            valid_boot_id(boot_id).then(|| boot_id.to_owned())
        })
        .as_deref()
}

#[cfg(target_os = "macos")]
fn macos_boot_seconds() -> Option<u64> {
    let mut time = libc::timeval {
        tv_sec: 0,
        tv_usec: 0,
    };
    let mut len = std::mem::size_of_val(&time);
    // SAFETY: the sole output buffer is a timeval with the supplied size.
    let result = unsafe {
        libc::sysctlbyname(
            c"kern.boottime".as_ptr(),
            std::ptr::from_mut(&mut time).cast(),
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    };
    if result != 0 || len != std::mem::size_of_val(&time) || time.tv_sec <= 0 {
        return None;
    }
    u64::try_from(time.tv_sec).ok()
}

pub async fn terminate_processes() -> Result<()> {
    let Some(scope) = SCOPE.get() else { return Ok(()); };
    scope.stopping.store(true, Ordering::SeqCst);
    if !scope.leased.load(Ordering::SeqCst) { return Ok(()); }
    let _cleanup = scope.cleanup.lock().await;
    let records = scope.groups.lock().unwrap_or_else(|e| e.into_inner()).clone();
    verify_resource(scope)?;
    // Within this live owner, the recorded groups remain ours even after their
    // leaders exit. Across a host crash, retire() requires an exact birth.
    for record in &records {
        if let Some(start) = process_start(record.pid) {
            ensure!(start == record.start, "upstream process ID has been reused; refusing to signal it");
        }
        signal(record.pid, libc::SIGTERM);
    }
    tokio::time::sleep(std::time::Duration::from_millis(150)).await;
    for record in &records { if group_exists(record.pid) { signal(record.pid, libc::SIGKILL); } }
    for _ in 0..100 {
        if records.iter().all(|r| !group_exists(r.pid)) { break; }
        tokio::time::sleep(std::time::Duration::from_millis(10)).await;
    }
    ensure!(records.iter().all(|r| !group_exists(r.pid)), "owned upstream processes are still retiring");
    verify_resource(scope)?;
    persist(&scope.path, &[])?;
    scope.groups.lock().unwrap_or_else(|e| e.into_inner()).clear();
    Ok(())
}

async fn retire(records: &[Owned]) -> Result<()> {
    for record in records {
        ensure!(record.pid > 1 && record.pid <= i32::MAX as u32, "invalid upstream process identity");
        if !group_exists(record.pid) { continue; }
        ensure!(process_start(record.pid).as_deref() == Some(&record.start),
            "previous upstream group cannot yet be identified; refusing duplicate execution");
        // SAFETY: getpgid takes a validated process ID, no pointers.
        ensure!(unsafe { libc::getpgid(record.pid as i32) } == record.pid as i32, "previous upstream group differs");
        signal(record.pid, libc::SIGTERM);
    }
    if records.iter().any(|r| group_exists(r.pid)) {
        tokio::time::sleep(std::time::Duration::from_millis(150)).await;
        for record in records { if group_exists(record.pid) { signal(record.pid, libc::SIGKILL); } }
        // Do not open a new runtime until the previous owned group is gone.
        for _ in 0..100 {
            if records.iter().all(|r| !group_exists(r.pid)) { return Ok(()); }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        ensure!(records.iter().all(|r| !group_exists(r.pid)), "previous upstream processes are still retiring");
    }
    Ok(())
}

fn group_exists(pid: u32) -> bool {
    if pid <= 1 || pid > i32::MAX as u32 { return false; }
    // SAFETY: kill with signal zero observes this specific process group.
    unsafe { libc::kill(-(pid as i32), 0) == 0 || io::Error::last_os_error().raw_os_error() == Some(libc::EPERM) }
}
fn signal(pid: u32, signal: i32) {
    if pid > 1 && pid <= i32::MAX as u32 {
        // SAFETY: each PID came from this host's child or a verified birth.
        unsafe { libc::kill(-(pid as i32), signal); }
    }
}

fn process_start(pid: u32) -> Option<String> {
    #[cfg(target_os = "macos")]
    {
        // SAFETY: libproc writes exactly the supplied proc_bsdinfo allocation.
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let size = std::mem::size_of_val(&info) as i32;
        let read = unsafe { libc::proc_pidinfo(pid as i32, libc::PROC_PIDTBSDINFO, 0, (&mut info as *mut libc::proc_bsdinfo).cast(), size) };
        (read == size).then(|| format!("{}:{}", info.pbi_start_tvsec, info.pbi_start_tvusec))
    }
    #[cfg(target_os = "linux")]
    {
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        let fields = stat.rsplit_once(')')?.1.split_whitespace().collect::<Vec<_>>();
        Some(format!("{}:{}", std::fs::read_to_string("/proc/sys/kernel/random/boot_id").ok()?.trim(), fields.get(19)?))
    }
}

fn file_resource(metadata: &std::fs::Metadata) -> String {
    use std::os::unix::fs::MetadataExt;
    format!("{}:{}", metadata.dev(), metadata.ino())
}

fn verify_resource(scope: &Scope) -> Result<String> {
    let expected = scope.resource.lock().unwrap_or_else(|e| e.into_inner()).clone()
        .context("upstream execution lease was not acquired")?;
    let current = file_resource(&std::fs::metadata(scope.path.with_file_name("runtime.lock"))?);
    ensure!(expected == current, "upstream data resource changed");
    Ok(expected)
}
