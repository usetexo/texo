//! Session-wide OS process discovery and termination.
//!
//! Catches escaped background processes (e.g. dev servers, watchers, detached
//! `setsid`/`setpgid` jobs) that outlive PTY SIGHUP or upstream process-group
//! signals:
//!
//! 1. **Primary signal**: processes owned by the current UID carrying
//!    `TEXO_PROCESS_SCOPE=<exact_scope>`.
//! 2. **Fallback signal** (important on macOS without cgroups): processes owned
//!    by the current UID whose `cwd` resides inside an exclusive managed/isolated
//!    directory belonging solely to this session, and which do not belong to a
//!    different `TEXO_PROCESS_SCOPE`.
//!
//! Every signal verifies both `pid` and immutable process `birth` timestamp to
//! eliminate PID-reuse accidents, and explicitly skips the broker itself,
//! child ctx sessions, and known cross-session shared daemons.

use std::path::{Path, PathBuf};
use std::time::Duration;

use texo_proto::cleanup::ProcessInfo;
use texo_proto::paths::PROCESS_SCOPE_ENV;

/// Known cross-session shared daemons that should not be killed merely because
/// they happened to be lazily spawned during one session.
const SHARED_DAEMON_NAMES: &[&str] = &[
    "texo-broker",
    "watchman",
    "GradleDaemon",
    "launchd",
    "systemd",
];

#[derive(Clone, Debug)]
pub struct ScopedProcess {
    pub pid: u32,
    pub birth: String,
    pub name: String,
    pub cwd: Option<PathBuf>,
    pub reason: String,
}

/// Immutable kernel birth identity, paired with a PID before signaling it.
pub fn process_identity(pid: u32) -> Option<String> { process_birth(pid) }

impl ScopedProcess {
    pub fn to_info(&self) -> ProcessInfo {
        ProcessInfo {
            pid: self.pid,
            name: self.name.clone(),
            cwd: self.cwd.clone(),
            reason: self.reason.clone(),
        }
    }
}

/// Discover live processes owned by the current UID belonging to `scope_value`
/// or anchored inside `exclusive_dirs`.
pub fn discover_session_processes(
    scope_value: &str,
    exclusive_dirs: &[PathBuf],
) -> Vec<ScopedProcess> {
    let canonical_dirs=canonical_dirs(exclusive_dirs);
    discover_platform(PROCESS_SCOPE_ENV, scope_value, &canonical_dirs)
}

/// Gracefully terminate (`SIGTERM`) then force-kill (`SIGKILL`) every process
/// belonging to `scope_value` or anchored inside `exclusive_dirs`.
pub async fn terminate_session_processes(
    scope_value: &str,
    exclusive_dirs: &[PathBuf],
) -> (Vec<u32>, Vec<ProcessInfo>) {
    terminate_named_scope(PROCESS_SCOPE_ENV, scope_value, exclusive_dirs).await
}

/// A narrower process scope, orthogonal to the parent Texo session scope.
/// Used by a native PTY owner to retire orphaned tools without its panel bridge.
pub async fn terminate_named_scope(
    key: &str, scope_value: &str, exclusive_dirs: &[PathBuf],
) -> (Vec<u32>, Vec<ProcessInfo>) {
    let scope = scope_value.to_string();
    let dirs = canonical_dirs(exclusive_dirs);
    let key1=key.to_owned();
    let initial = tokio::task::spawn_blocking(move || discover_platform(&key1, &scope, &dirs))
        .await
        .unwrap_or_default();

    if initial.is_empty() {
        return (Vec::new(), Vec::new());
    }

    // Round 1: SIGTERM verified targets.
    for proc_entry in &initial {
        signal_verified(proc_entry, rustix::process::Signal::TERM);
    }

    // Wait up to 800ms for graceful shutdown.
    let deadline = tokio::time::Instant::now() + Duration::from_millis(800);
    while tokio::time::Instant::now() < deadline {
        if initial.iter().all(|p| !is_same_process_alive(p)) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }

    // Round 2: re-discover in case a process forked during shutdown, and SIGKILL
    // any stubborn survivors.
    let scope2 = scope_value.to_string();
    let dirs2 = canonical_dirs(exclusive_dirs);
    let mut survivors: Vec<ScopedProcess> = initial
        .iter()
        .filter(|p| is_same_process_alive(p))
        .cloned()
        .collect();
    let key2=key.to_owned();
    if let Ok(extra) =
        tokio::task::spawn_blocking(move || discover_platform(&key2, &scope2, &dirs2)).await
    {
        for item in extra {
            if !survivors.iter().any(|s| s.pid == item.pid) {
                survivors.push(item);
            }
        }
    }

    for proc_entry in &survivors {
        signal_verified(proc_entry, rustix::process::Signal::KILL);
    }

    // Wait up to 500ms for SIGKILL reaping.
    let kill_deadline = tokio::time::Instant::now() + Duration::from_millis(500);
    while tokio::time::Instant::now() < kill_deadline {
        if survivors.iter().all(|p| !is_same_process_alive(p)) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }

    let mut terminated = Vec::new();
    let mut remaining = Vec::new();
    let mut seen = std::collections::BTreeSet::new();
    for p in initial.into_iter().chain(survivors.into_iter()) {
        if !seen.insert(p.pid) {
            continue;
        }
        if is_same_process_alive(&p) {
            remaining.push(p.to_info());
        } else {
            terminated.push(p.pid);
        }
    }
    (terminated, remaining)
}

fn canonical_dirs(dirs: &[PathBuf]) -> Vec<PathBuf> {
    dirs.iter().filter(|p|p.is_absolute()).map(|p|p.canonicalize().unwrap_or_else(|_|p.clone())).collect()
}

fn is_excluded_name(name: &str) -> bool {
    SHARED_DAEMON_NAMES
        .iter()
        .any(|blocked| name.eq_ignore_ascii_case(blocked))
}

fn cwd_matches_exclusive(cwd: &Path, exclusive_dirs: &[PathBuf]) -> bool {
    if exclusive_dirs.is_empty() {
        return false;
    }
    let canonical = cwd.canonicalize().unwrap_or_else(|_| cwd.to_path_buf());
    exclusive_dirs.iter().any(|dir| canonical.starts_with(dir))
}

fn signal_verified(entry: &ScopedProcess, signal: rustix::process::Signal) {
    if !is_same_process_alive(entry) {
        return;
    }
    let Some(pid) = rustix::process::Pid::from_raw(entry.pid as i32) else {
        return;
    };
    // If this process leads its own process group (and isn't sharing our pgid),
    // signal the group so immediate children exit together; otherwise signal the PID.
    let own_pgid = rustix::process::getpgrp();
    let target_pgid = rustix::process::getpgid(Some(pid)).ok();
    if target_pgid == Some(pid) && target_pgid != Some(own_pgid) {
        let _ = rustix::process::kill_process_group(pid, signal);
    }
    let _ = rustix::process::kill_process(pid, signal);
}

fn is_same_process_alive(entry: &ScopedProcess) -> bool {
    process_birth(entry.pid).as_deref() == Some(entry.birth.as_str())
}

struct RawProc {
    pid: u32,
    ppid: u32,
    birth: String,
    name: String,
    env_scope: Option<String>,
    cwd: Option<PathBuf>,
    excluded: bool,
}

fn resolve_matches(
    procs: Vec<RawProc>,
    scope_value: &str,
    exclusive_dirs: &[PathBuf],
) -> Vec<ScopedProcess> {
    use std::collections::HashMap;

    let mut matched: HashMap<u32, &'static str> = HashMap::new();
    // 1. Seed with direct TEXO_PROCESS_SCOPE matches.
    for p in &procs {
        if !p.excluded && p.env_scope.as_deref() == Some(scope_value) {
            matched.insert(p.pid, "process_scope");
        }
    }
    // 2. Seed with exclusive managed-cwd matches (only when not belonging to another texo session).
    if !exclusive_dirs.is_empty() {
        for p in &procs {
            if !p.excluded
                && p.env_scope.is_none()
                && !matched.contains_key(&p.pid)
                && p.cwd
                    .as_deref()
                    .is_some_and(|c| cwd_matches_exclusive(c, exclusive_dirs))
            {
                matched.insert(p.pid, "managed_cwd");
            }
        }
    }
    // 3. Propagate down the PPID tree (catches Apple-signed /bin/* or env-cleared children
    //    whose parent is inside this session), stopping at any different TEXO_PROCESS_SCOPE.
    loop {
        let mut added = false;
        for p in &procs {
            if p.excluded || matched.contains_key(&p.pid) {
                continue;
            }
            if p.env_scope.is_some() && p.env_scope.as_deref() != Some(scope_value) {
                continue;
            }
            if let Some(&parent_reason) = matched.get(&p.ppid) {
                matched.insert(p.pid, parent_reason);
                added = true;
            }
        }
        if !added {
            break;
        }
    }

    procs
        .into_iter()
        .filter_map(|p| {
            let reason = matched.get(&p.pid)?;
            Some(ScopedProcess {
                pid: p.pid,
                birth: p.birth,
                name: p.name,
                cwd: p.cwd,
                reason: (*reason).into(),
            })
        })
        .collect()
}

// ── macOS implementation ─────────────────────────────────────────────────────

#[cfg(target_os = "macos")]
fn discover_platform(scope_key: &str, scope_value: &str, exclusive_dirs: &[PathBuf]) -> Vec<ScopedProcess> {
    let my_pid = std::process::id();
    let my_uid = unsafe { libc::geteuid() };
    let pids = list_all_pids_macos();
    let mut raw = Vec::new();

    for pid in pids {
        if pid <= 1 || pid == my_pid {
            continue;
        }
        let Some((uid, ppid, birth, name)) = bsd_info_macos(pid) else {
            continue;
        };
        if uid != my_uid {
            continue;
        }
        let proc_args = read_procargs2_macos(pid, scope_key);
        let is_engine = proc_args
            .as_ref()
            .is_some_and(|pa| pa.argv.get(1).is_some_and(|a| matches!(a.as_str(), "engine" | "__engine" | "__broker")));
        let excluded = is_excluded_name(&name) || is_engine;
        let env_scope = proc_args.and_then(|pa| pa.scope);
        let need_cwd = env_scope.as_deref() == Some(scope_value)
            || (env_scope.is_none() && !exclusive_dirs.is_empty());
        let cwd = if need_cwd {
            process_cwd_macos(pid)
        } else {
            None
        };
        raw.push(RawProc {
            pid,
            ppid,
            birth,
            name,
            env_scope,
            cwd,
            excluded,
        });
    }
    resolve_matches(raw, scope_value, exclusive_dirs)
}

#[cfg(target_os = "macos")]
fn list_all_pids_macos() -> Vec<u32> {
    let count = unsafe { libc::proc_listallpids(std::ptr::null_mut(), 0) };
    if count <= 0 {
        return Vec::new();
    }
    let mut buf = vec![0i32; (count as usize) + 64];
    let bytes = (buf.len() * std::mem::size_of::<i32>()) as libc::c_int;
    let filled = unsafe { libc::proc_listallpids(buf.as_mut_ptr().cast(), bytes) };
    if filled <= 0 {
        return Vec::new();
    }
    let n = (filled as usize).min(buf.len());
    buf[..n]
        .iter()
        .copied()
        .filter(|&p| p > 0)
        .map(|p| p as u32)
        .collect()
}

#[cfg(target_os = "macos")]
fn bsd_info_macos(pid: u32) -> Option<(u32, u32, String, String)> {
    let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of_val(&info) as libc::c_int;
    let read = unsafe {
        libc::proc_pidinfo(
            pid as libc::c_int,
            libc::PROC_PIDTBSDINFO,
            0,
            (&mut info as *mut libc::proc_bsdinfo).cast(),
            size,
        )
    };
    if read != size {
        return None;
    }
    if info.pbi_status == libc::SZOMB { return None; }
    let birth = format!("{}:{}", info.pbi_start_tvsec, info.pbi_start_tvusec);
    let raw_name = if info.pbi_name[0] != 0 {
        &info.pbi_name[..]
    } else {
        &info.pbi_comm[..]
    };
    let nul = raw_name.iter().position(|&c| c == 0).unwrap_or(raw_name.len());
    let bytes: Vec<u8> = raw_name[..nul].iter().map(|&c| c as u8).collect();
    let name = String::from_utf8_lossy(&bytes).into_owned();
    Some((info.pbi_uid, info.pbi_ppid, birth, name))
}

#[cfg(target_os = "macos")]
fn process_birth(pid: u32) -> Option<String> {
    bsd_info_macos(pid).map(|(_, _, birth, _)| birth)
}

#[cfg(target_os = "macos")]
fn process_cwd_macos(pid: u32) -> Option<PathBuf> {
    let mut info: libc::proc_vnodepathinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of_val(&info) as libc::c_int;
    let read = unsafe {
        libc::proc_pidinfo(
            pid as libc::c_int,
            libc::PROC_PIDVNODEPATHINFO,
            0,
            (&mut info as *mut libc::proc_vnodepathinfo).cast(),
            size,
        )
    };
    if read != size {
        return None;
    }
    let raw = &info.pvi_cdir.vip_path;
    // SAFETY: vip_path is a fixed-size C char buffer ([c_char; 1024] or [[c_char; 32]; 32]).
    let all_bytes = unsafe {
        std::slice::from_raw_parts(raw.as_ptr().cast::<u8>(), std::mem::size_of_val(raw))
    };
    let nul = all_bytes.iter().position(|&b| b == 0).unwrap_or(all_bytes.len());
    if nul == 0 {
        return None;
    }
    let text = String::from_utf8_lossy(&all_bytes[..nul]);
    Some(PathBuf::from(text.as_ref()))
}

#[cfg(target_os = "macos")]
struct ProcArgs {
    argv: Vec<String>,
    scope: Option<String>,
}

#[cfg(target_os = "macos")]
fn kern_argmax_macos() -> usize {
    static ARGMAX: std::sync::OnceLock<usize> = std::sync::OnceLock::new();
    *ARGMAX.get_or_init(|| {
        let mut mib = [libc::CTL_KERN, libc::KERN_ARGMAX];
        let mut argmax: libc::c_int = 0;
        let mut size = std::mem::size_of_val(&argmax);
        let rc = unsafe {
            libc::sysctl(
                mib.as_mut_ptr(),
                mib.len() as libc::c_uint,
                (&mut argmax as *mut libc::c_int).cast(),
                &mut size,
                std::ptr::null_mut(),
                0,
            )
        };
        if rc == 0 && argmax > 0 {
            (argmax as usize).min(2 * 1024 * 1024)
        } else {
            262_144
        }
    })
}

#[cfg(target_os = "macos")]
fn read_procargs2_macos(pid: u32, scope_key: &str) -> Option<ProcArgs> {
    // XNU KERN_PROCARGS2 requires a pre-allocated buffer (passing NULL returns EINVAL).
    let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid as libc::c_int];
    let mut size: libc::size_t = kern_argmax_macos();
    let mut buf = vec![0u8; size];
    if unsafe {
        libc::sysctl(
            mib.as_mut_ptr(),
            mib.len() as libc::c_uint,
            buf.as_mut_ptr().cast(),
            &mut size,
            std::ptr::null_mut(),
            0,
        )
    } != 0
        || size < 4
    {
        return None;
    }
    buf.truncate(size);
    parse_procargs2(&buf, scope_key)
}

#[cfg(target_os = "macos")]
fn parse_procargs2(buf: &[u8], scope_key: &str) -> Option<ProcArgs> {
    if buf.len() < 4 {
        return None;
    }
    let argc = i32::from_ne_bytes([buf[0], buf[1], buf[2], buf[3]]);
    if !(0..=65536).contains(&argc) {
        return None;
    }
    let mut pos = 4;
    // Skip exec_path\0
    while pos < buf.len() && buf[pos] != 0 {
        pos += 1;
    }
    // Skip NUL padding between exec_path and argv[0]
    while pos < buf.len() && buf[pos] == 0 {
        pos += 1;
    }
    let mut argv = Vec::with_capacity((argc as usize).min(8));
    for i in 0..(argc as usize) {
        let start = pos;
        while pos < buf.len() && buf[pos] != 0 {
            pos += 1;
        }
        if i < 4 {
            argv.push(String::from_utf8_lossy(&buf[start..pos]).into_owned());
        }
        if pos < buf.len() {
            pos += 1; // skip trailing NUL
        }
    }
    let prefix = format!("{scope_key}=");
    let prefix_bytes = prefix.as_bytes();
    let mut scope = None;
    while pos < buf.len() {
        while pos < buf.len() && buf[pos] == 0 {
            pos += 1;
        }
        if pos >= buf.len() {
            break;
        }
        let start = pos;
        while pos < buf.len() && buf[pos] != 0 {
            pos += 1;
        }
        let entry = &buf[start..pos];
        if let Some(rest) = entry.strip_prefix(prefix_bytes) {
            scope = Some(String::from_utf8_lossy(rest).into_owned());
            break;
        }
    }
    Some(ProcArgs { argv, scope })
}

// ── Linux implementation ─────────────────────────────────────────────────────

#[cfg(target_os = "linux")]
fn discover_platform(scope_key: &str, scope_value: &str, exclusive_dirs: &[PathBuf]) -> Vec<ScopedProcess> {
    use std::os::unix::fs::MetadataExt;
    let my_pid = std::process::id();
    let my_uid = rustix::process::geteuid().as_raw();
    let Ok(entries) = std::fs::read_dir("/proc") else {
        return Vec::new();
    };
    let mut raw = Vec::new();
    for entry in entries.flatten() {
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        let Ok(pid) = name.parse::<u32>() else {
            continue;
        };
        if pid <= 1 || pid == my_pid {
            continue;
        }
        let proc_dir = entry.path();
        let Ok(meta) = std::fs::metadata(&proc_dir) else {
            continue;
        };
        if meta.uid() != my_uid {
            continue;
        }
        let Some((ppid, birth, comm)) = stat_linux(pid) else {
            continue;
        };
        let is_engine = std::fs::read(proc_dir.join("cmdline"))
            .ok()
            .is_some_and(|cmdline| {
                let mut parts = cmdline.split(|&b| b == 0);
                let _ = parts.next();
                matches!(parts.next(), Some(b"engine" | b"__engine" | b"__broker"))
            });
        let excluded = is_excluded_name(&comm) || is_engine;
        let env_scope = read_environ_scope_linux(pid, scope_key);
        let cwd = std::fs::read_link(proc_dir.join("cwd")).ok();
        raw.push(RawProc {
            pid,
            ppid,
            birth,
            name: comm,
            env_scope,
            cwd,
            excluded,
        });
    }
    resolve_matches(raw, scope_value, exclusive_dirs)
}

#[cfg(target_os = "linux")]
fn stat_linux(pid: u32) -> Option<(u32, String, String)> {
    let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    let open = stat.find('(')?;
    let close = stat.rfind(')')?;
    let comm = stat[open + 1..close].to_string();
    let fields: Vec<&str> = stat[close + 1..].split_whitespace().collect();
    if matches!(fields.first().copied(),Some("Z" | "X")) { return None; }
    let ppid = fields.get(1)?.parse::<u32>().ok()?;
    let boot = std::fs::read_to_string("/proc/sys/kernel/random/boot_id").ok()?;
    let birth = format!("{}:{}", boot.trim(), fields.get(19)?);
    Some((ppid, birth, comm))
}

#[cfg(target_os = "linux")]
fn process_birth(pid: u32) -> Option<String> {
    stat_linux(pid).map(|(_, birth, _)| birth)
}

#[cfg(target_os = "linux")]
fn read_environ_scope_linux(pid: u32, scope_key: &str) -> Option<String> {
    let bytes = std::fs::read(format!("/proc/{pid}/environ")).ok()?;
    let prefix = format!("{scope_key}=");
    let prefix_bytes = prefix.as_bytes();
    for item in bytes.split(|&b| b == 0) {
        if let Some(rest) = item.strip_prefix(prefix_bytes) {
            return Some(String::from_utf8_lossy(rest).into_owned());
        }
    }
    None
}

// ── Fallback stub for other targets ──────────────────────────────────────────

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn discover_platform(_scope_key: &str, _scope_value: &str, _exclusive_dirs: &[PathBuf]) -> Vec<ScopedProcess> {
    Vec::new()
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn process_birth(_pid: u32) -> Option<String> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::process::CommandExt;
    use std::process::{Command, Stdio};

    fn dev_sleeper_command() -> Command {
        // Use python3 (non-Apple-platform binary) to mirror real dev servers
        // (node/python/cargo/vite), since macOS SIP redacts envp on /bin/sleep.
        let mut cmd = Command::new("python3");
        cmd.args(["-c", "import time; time.sleep(30)"]);
        cmd
    }

    #[tokio::test]
    async fn terminates_detached_setsid_process_carrying_scope() {
        let scope = format!("texo-scope:test:{}", texo_proto::now_millis());
        let mut cmd = dev_sleeper_command();
        cmd.env(PROCESS_SCOPE_ENV, &scope)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        unsafe {
            cmd.pre_exec(|| {
                rustix::process::setsid()
                    .map(|_| ())
                    .map_err(std::io::Error::from)
            });
        }
        let mut child = cmd.spawn().unwrap();
        let pid = child.id();
        tokio::time::sleep(Duration::from_millis(80)).await;

        let found = discover_session_processes(&scope, &[]);
        assert!(
            found.iter().any(|p| p.pid == pid && p.reason == "process_scope"),
            "detached setsid child {pid} must be discovered by {PROCESS_SCOPE_ENV}: {found:?}"
        );

        let (terminated, remaining) = terminate_session_processes(&scope, &[]).await;
        let _ = child.wait();
        assert!(terminated.contains(&pid), "expected {pid} in {terminated:?}");
        assert!(remaining.is_empty(), "unexpected survivors: {remaining:?}");
    }

    #[tokio::test]
    async fn does_not_kill_process_belonging_to_another_session_scope() {
        let parent_scope = format!("texo-scope:parent:{}", texo_proto::now_millis());
        let child_scope = format!("texo-scope:child:{}", texo_proto::now_millis());
        let dir = tempfile::tempdir().unwrap();
        let mut cmd = dev_sleeper_command();
        cmd.current_dir(dir.path())
            .env(PROCESS_SCOPE_ENV, &child_scope)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        let mut child = cmd.spawn().unwrap();
        let pid = child.id();
        tokio::time::sleep(Duration::from_millis(80)).await;

        let found = discover_session_processes(&parent_scope, &[dir.path().to_path_buf()]);
        assert!(
            !found.iter().any(|p| p.pid == pid),
            "process with another TEXO_PROCESS_SCOPE must never be selected: {found:?}"
        );

        let _ = child.kill();
        let _ = child.wait();
    }

    #[tokio::test]
    async fn catches_env_stripped_process_anchored_in_exclusive_managed_dir() {
        let scope = format!("texo-scope:cwdtest:{}", texo_proto::now_millis());
        let dir = tempfile::tempdir().unwrap();
        let mut cmd = Command::new("/bin/sleep");
        cmd.arg("30")
            .current_dir(dir.path())
            .env_clear()
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        unsafe {
            cmd.pre_exec(|| {
                rustix::process::setsid()
                    .map(|_| ())
                    .map_err(std::io::Error::from)
            });
        }
        let mut child = cmd.spawn().unwrap();
        let pid = child.id();

        let found = discover_session_processes(&scope, &[dir.path().to_path_buf()]);
        assert!(
            found.iter().any(|p| p.pid == pid && p.reason == "managed_cwd"),
            "env-cleared process in exclusive dir should be caught by cwd fallback: {found:?}"
        );

        let (terminated, remaining) =
            terminate_session_processes(&scope, &[dir.path().to_path_buf()]).await;
        let _ = child.wait();
        assert!(terminated.contains(&pid));
        assert!(remaining.is_empty());
    }

    #[tokio::test]
    async fn termination_normalizes_symlinked_exclusive_directories() {
        let root=tempfile::tempdir().unwrap();
        let real=root.path().join("real"); let alias=root.path().join("alias");
        std::fs::create_dir(&real).unwrap();
        std::os::unix::fs::symlink(&real,&alias).unwrap();
        let mut child=Command::new("/bin/sleep").arg("30").current_dir(&real).env_clear()
            .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn().unwrap();
        let pid=child.id();
        tokio::time::sleep(Duration::from_millis(80)).await;
        let scope=format!("alias-test:{}",texo_proto::now_millis());
        assert!(discover_session_processes(&scope,std::slice::from_ref(&alias)).iter().any(|p|p.pid==pid));
        let (terminated,remaining)=terminate_session_processes(&scope,&[alias]).await;
        let _=child.wait();
        assert!(terminated.contains(&pid));
        assert!(remaining.is_empty());
    }
}
