//!
//!

use std::collections::VecDeque;
use std::path::PathBuf;
use std::time::Duration;

use rustix::process::Pid;

pub const POLL_INTERVAL: Duration = Duration::from_secs(1);

///
pub fn program_name(pid: i32) -> Option<String> {
    if pid <= 0 {
        return None;
    }
    resolve_program_name(pid)
}

struct ProcInfo {
    argv: Vec<String>,
    exec_path: Option<String>,
    fallback_path: Option<String>,
    #[cfg(target_os = "linux")]
    comm: Option<String>,
}

fn resolve_program_name(pid: i32) -> Option<String> {
    let info = read_proc_info(pid)?;
    if let Some(agent) = known_agent_from_argv(
        &info.argv,
        info.exec_path.as_deref(),
        info.fallback_path.as_deref(),
    ) {
        return Some(agent.to_string());
    }
    if let Some(agent) = find_foreground_descendant_agent(pid) {
        return Some(agent.to_string());
    }
    non_agent_name(&info)
}

#[cfg(target_os = "macos")]
fn non_agent_name(info: &ProcInfo) -> Option<String> {
    info.argv
        .first()
        .and_then(|s| clean_name(s))
        .or_else(|| info.exec_path.as_deref().and_then(clean_name))
        .or_else(|| info.fallback_path.as_deref().and_then(clean_name))
        .map(str::to_string)
}

#[cfg(target_os = "linux")]
fn non_agent_name(info: &ProcInfo) -> Option<String> {
    info.comm
        .as_deref()
        .and_then(clean_name)
        .or_else(|| info.argv.first().and_then(|s| clean_name(s)))
        .or_else(|| info.fallback_path.as_deref().and_then(clean_name))
        .map(str::to_string)
}

fn clean_name(raw: &str) -> Option<&str> {
    let base = raw.rsplit('/').next().unwrap_or(raw).trim();
    let stripped = base.strip_prefix('-').unwrap_or(base);
    (!stripped.is_empty()).then_some(stripped)
}

fn known_agent_name(name: &str) -> Option<&'static str> {
    match name {
        "claude" | "claude-code" => Some("claude"),
        "codex" => Some("codex"),
        "opencode" => Some("opencode"),
        "agy" => Some("agy"),
        "antigravity" => Some("antigravity"),
        "texo-agent" => Some("texo-agent"),
        "mcode" | ".mcode-launcher" | "minimax-code" => Some("mcode"),
        "kimi" | "kimi-cli" | "kimi_cli" => Some("kimi"),
        "grok" => Some("grok"),
        "dsh-tui" | "deepseek-tui" => Some("dsh-tui"),
        "pi" | "pi-coding-agent" => Some("pi"),
        "crush" => Some("crush"),
        _ => None,
    }
}

fn known_agent_from_path(path: &str) -> Option<&'static str> {
    if let Some(name) = clean_name(path) {
        if let Some(agent) = known_agent_name(name) {
            return Some(agent);
        }
        for ext in [".js", ".mjs", ".cjs", ".ts", ".py", ".sh"] {
            if let Some(stem) = name.strip_suffix(ext) {
                let mapped = match stem {
                    "claude" | "claude-code" => Some("claude"),
                    "codex" => Some("codex"),
                    "opencode" => Some("opencode"),
                    "dsh-tui" | "deepseek-tui" => Some("dsh-tui"),
                    "mcode" | "minimax-code" => Some("mcode"),
                    "antigravity" => Some("antigravity"),
                    "texo-agent" => Some("texo-agent"),
                    _ => None,
                };
                if mapped.is_some() {
                    return mapped;
                }
            }
        }
    }
    let parts: Vec<&str> = path.split('/').filter(|p| !p.is_empty()).collect();
    if parts
        .windows(3)
        .any(|w| w[0] == "claude" && w[1] == "versions" && !w[2].is_empty())
    {
        return Some("claude");
    }
    if parts
        .windows(2)
        .any(|w| w == ["@anthropic-ai", "claude-code"])
    {
        return Some("claude");
    }
    if parts.windows(2).any(|w| w == ["@openai", "codex"]) {
        return Some("codex");
    }
    if parts.contains(&"pi-coding-agent") {
        return Some("pi");
    }
    if parts.contains(&".minimax-code") {
        return Some("mcode");
    }
    if let Some(nm) = parts.iter().rposition(|&p| p == "node_modules") {
        let after = &parts[nm + 1..];
        if after
            .iter()
            .any(|&p| matches!(p, "dsh-tui" | "deepseek-tui"))
        {
            return Some("dsh-tui");
        }
        if after.iter().any(|&p| matches!(p, "opencode" | "@opencode-ai")) {
            return Some("opencode");
        }
    }
    None
}

fn strip_package_version(spec: &str) -> &str {
    if let Some(after_scope) = spec.strip_prefix('@') {
        if let Some((scope_pkg, _)) = after_scope.split_once('@') {
            return &spec[..1 + scope_pkg.len()];
        }
        return spec;
    }
    spec.split_once('@').map_or(spec, |(pkg, _)| pkg)
}

fn known_agent_package(spec: &str) -> Option<&'static str> {
    let pkg = strip_package_version(spec);
    match pkg {
        "@anthropic-ai/claude-code" => Some("claude"),
        "@openai/codex" => Some("codex"),
        "opencode" | "opencode-ai" => Some("opencode"),
        "@deepseek-harness-tui/dsh-tui" => Some("dsh-tui"),
        "@earendil-works/pi-coding-agent" | "pi-coding-agent" => Some("pi"),
        "kimi-cli" => Some("kimi"),
        "minimax-code" => Some("mcode"),
        _ => known_agent_from_path(pkg),
    }
}

fn known_agent_from_argv(
    argv: &[String],
    exec_path: Option<&str>,
    fallback_path: Option<&str>,
) -> Option<&'static str> {
    let mut idx = 0;
    for _ in 0..4 {
        let Some(arg) = argv.get(idx) else {
            break;
        };
        if clean_name(arg) != Some("env") {
            break;
        }
        idx += 1;
        while let Some(next) = argv.get(idx) {
            if next == "--" {
                idx += 1;
                break;
            }
            if matches!(next.as_str(), "-u" | "-C" | "-P") {
                idx += 2;
                continue;
            }
            if matches!(
                next.as_str(),
                "-i" | "-" | "-0" | "--null" | "-v" | "-S" | "--split-string"
            ) {
                idx += 1;
                continue;
            }
            if !next.starts_with('/') && next.contains('=') {
                idx += 1;
                continue;
            }
            break;
        }
    }

    if let Some(arg) = argv.get(idx) {
        if let Some(agent) = known_agent_from_path(arg) {
            return Some(agent);
        }
        if !arg.contains('/')
            && arg.chars().any(char::is_whitespace)
            && let Some(first_word) = arg.split_whitespace().next()
            && let Some(agent) = known_agent_name(first_word)
        {
            return Some(agent);
        }
    }
    if let Some(agent) = exec_path.and_then(known_agent_from_path) {
        return Some(agent);
    }
    if let Some(agent) = fallback_path.and_then(known_agent_from_path) {
        return Some(agent);
    }

    let cmd_arg = argv.get(idx)?;
    let cmd_name = clean_name(cmd_arg)?;
    if cmd_name == "texo" {
        return match argv.get(idx + 1).map(String::as_str) {
            Some("minimax-tui") => Some("mcode"),
            Some("kimi-tui") => Some("kimi"),
            Some("grok-tui") => Some("grok"),
            Some("deepseek-tui") => Some("dsh-tui"),
            _ => None,
        };
    }

    let cmd = cmd_name.to_ascii_lowercase();
    match cmd.as_str() {
        "node" | "nodejs" | "bun" | "deno" => {
            let is_bun_or_deno = matches!(cmd.as_str(), "bun" | "deno");
            let mut saw_run = false;
            let mut i = idx + 1;
            while let Some(arg) = argv.get(i) {
                if matches!(
                    arg.as_str(),
                    "-e" | "--eval" | "-p" | "--print" | "-c" | "--check" | "--"
                ) {
                    return None;
                }
                if matches!(
                    arg.as_str(),
                    "-r" | "--require"
                        | "--import"
                        | "--loader"
                        | "--conditions"
                        | "-C"
                        | "--env-file"
                        | "--preload"
                        | "--cwd"
                        | "--config"
                ) {
                    i += 2;
                    continue;
                }
                if arg.starts_with('-') {
                    i += 1;
                    continue;
                }
                if is_bun_or_deno && !saw_run {
                    if arg == "x" {
                        i += 1;
                        while let Some(pkg) = argv.get(i) {
                            if pkg == "--" {
                                return None;
                            }
                            if pkg.starts_with('-') {
                                i += 1;
                                continue;
                            }
                            return known_agent_package(pkg);
                        }
                        return None;
                    }
                    if arg == "run" {
                        saw_run = true;
                        i += 1;
                        continue;
                    }
                }
                return known_agent_from_path(arg);
            }
            None
        }
        "python" | "pypy3" => inspect_python_argv(argv, idx + 1),
        _ if cmd.starts_with("python3") => inspect_python_argv(argv, idx + 1),
        "sh" | "bash" | "zsh" | "dash" | "ksh" | "fish" => {
            let mut i = idx + 1;
            while let Some(arg) = argv.get(i) {
                if matches!(arg.as_str(), "-c" | "-s" | "--")
                    || (!arg.starts_with("--")
                        && arg.starts_with('-')
                        && arg[1..].chars().any(|c| matches!(c, 'c' | 's')))
                {
                    return None;
                }
                if matches!(arg.as_str(), "-o" | "+o") {
                    i += 2;
                    continue;
                }
                if arg.starts_with('-') || arg.starts_with('+') {
                    i += 1;
                    continue;
                }
                return known_agent_from_path(arg);
            }
            None
        }
        "npx" | "pnpx" | "bunx" | "uvx" => {
            let mut i = idx + 1;
            while let Some(arg) = argv.get(i) {
                if arg == "--" {
                    return None;
                }
                if matches!(
                    arg.as_str(),
                    "-p" | "--package" | "--from" | "--python" | "-c" | "--call" | "--registry"
                ) {
                    i += 2;
                    continue;
                }
                if arg.starts_with('-') {
                    i += 1;
                    continue;
                }
                return known_agent_package(arg);
            }
            None
        }
        _ => None,
    }
}

fn inspect_python_argv(argv: &[String], start: usize) -> Option<&'static str> {
    let mut i = start;
    while let Some(arg) = argv.get(i) {
        if matches!(arg.as_str(), "-c" | "--") {
            return None;
        }
        if arg == "-m" {
            return argv.get(i + 1).and_then(|m| known_agent_name(m));
        }
        if matches!(arg.as_str(), "-W" | "-X" | "--check-hash-based-pycs") {
            i += 2;
            continue;
        }
        if arg.starts_with('-') {
            i += 1;
            continue;
        }
        return known_agent_from_path(arg);
    }
    None
}

fn same_pgid(child: i32, leader: i32) -> bool {
    let Some(child_pid) = Pid::from_raw(child) else {
        return false;
    };
    let Some(leader_pid) = Pid::from_raw(leader) else {
        return false;
    };
    rustix::process::getpgid(Some(child_pid)).ok() == Some(leader_pid)
}

fn find_foreground_descendant_agent(leader: i32) -> Option<&'static str> {
    find_foreground_descendant_agent_with(leader, child_pids, same_pgid, |pid| {
        let info = read_proc_info(pid)?;
        known_agent_from_argv(
            &info.argv,
            info.exec_path.as_deref(),
            info.fallback_path.as_deref(),
        )
    })
}

fn find_foreground_descendant_agent_with<FChildren, FSamePgid, FAgent>(
    leader: i32,
    mut children_of: FChildren,
    mut is_same_pgid: FSamePgid,
    mut agent_of: FAgent,
) -> Option<&'static str>
where
    FChildren: FnMut(i32) -> Vec<i32>,
    FSamePgid: FnMut(i32, i32) -> bool,
    FAgent: FnMut(i32) -> Option<&'static str>,
{
    let mut queue = VecDeque::new();
    let mut visited = Vec::with_capacity(16);
    visited.push(leader);
    for child in children_of(leader) {
        if visited.len() >= 16 {
            break;
        }
        if !visited.contains(&child) {
            visited.push(child);
            queue.push_back((child, 1usize));
        }
    }
    while let Some((pid, depth)) = queue.pop_front() {
        if !is_same_pgid(pid, leader) {
            continue;
        }
        if let Some(agent) = agent_of(pid) {
            return Some(agent);
        }
        if depth >= 4 {
            continue;
        }
        for child in children_of(pid) {
            if visited.len() >= 16 {
                break;
            }
            if !visited.contains(&child) {
                visited.push(child);
                queue.push_back((child, depth + 1));
            }
        }
    }
    None
}

#[cfg(target_os = "macos")]
fn read_proc_info(pid: i32) -> Option<ProcInfo> {
    let fallback_path = proc_pidpath(pid);
    let args = read_procargs2(pid);
    if fallback_path.is_none() && args.is_none() {
        return None;
    }
    let (exec_path, argv) = args.unwrap_or((None, Vec::new()));
    Some(ProcInfo {
        argv,
        exec_path,
        fallback_path,
    })
}

#[cfg(target_os = "macos")]
fn proc_pidpath(pid: i32) -> Option<String> {
    let mut buf = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    let written = unsafe { libc::proc_pidpath(pid, buf.as_mut_ptr().cast(), buf.len() as u32) };
    if written <= 0 {
        return None;
    }
    buf.truncate(written as usize);
    String::from_utf8(buf).ok().filter(|s| !s.is_empty())
}

#[cfg(target_os = "macos")]
fn kern_argmax() -> usize {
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
fn read_procargs2(pid: i32) -> Option<(Option<String>, Vec<String>)> {
    const INITIAL_SIZE: usize = 64 * 1024;
    std::thread_local! {
        static BUF: std::cell::RefCell<Vec<u8>> = std::cell::RefCell::new(vec![0u8; INITIAL_SIZE]);
    }
    BUF.with_borrow_mut(|buf| {
        if buf.len() < INITIAL_SIZE {
            buf.resize(INITIAL_SIZE, 0);
        }
        let mut mib = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid as libc::c_int];
        let mut size: libc::size_t = buf.len();
        let mut rc = unsafe {
            libc::sysctl(
                mib.as_mut_ptr(),
                mib.len() as libc::c_uint,
                buf.as_mut_ptr().cast(),
                &mut size,
                std::ptr::null_mut(),
                0,
            )
        };
        if rc != 0 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ENOMEM) {
            let argmax = kern_argmax().max(INITIAL_SIZE);
            if argmax > buf.len() {
                buf.resize(argmax, 0);
                size = buf.len();
                rc = unsafe {
                    libc::sysctl(
                        mib.as_mut_ptr(),
                        mib.len() as libc::c_uint,
                        buf.as_mut_ptr().cast(),
                        &mut size,
                        std::ptr::null_mut(),
                        0,
                    )
                };
            }
        }
        if rc != 0 || size < 4 {
            return None;
        }
        parse_procargs2(&buf[..size])
    })
}

#[cfg(target_os = "macos")]
fn parse_procargs2(buf: &[u8]) -> Option<(Option<String>, Vec<String>)> {
    if buf.len() < 4 {
        return None;
    }
    let argc = i32::from_ne_bytes([buf[0], buf[1], buf[2], buf[3]]);
    if !(0..=65536).contains(&argc) {
        return None;
    }
    let mut pos = 4;
    while pos < buf.len() && buf[pos] != 0 {
        pos += 1;
    }
    let exec_path = (pos > 4).then(|| String::from_utf8_lossy(&buf[4..pos]).into_owned());
    while pos < buf.len() && buf[pos] == 0 {
        pos += 1;
    }
    let count = (argc as usize).min(16);
    let mut argv = Vec::with_capacity(count);
    for _ in 0..count {
        if pos >= buf.len() {
            break;
        }
        let start = pos;
        while pos < buf.len() && buf[pos] != 0 {
            pos += 1;
        }
        argv.push(String::from_utf8_lossy(&buf[start..pos]).into_owned());
        if pos < buf.len() {
            pos += 1;
        }
    }
    Some((exec_path, argv))
}

#[cfg(target_os = "macos")]
fn child_pids(pid: i32) -> Vec<i32> {
    if pid <= 0 {
        return Vec::new();
    }
    let mut buf = vec![0i32; 64];
    let bytes = (buf.len() * std::mem::size_of::<i32>()) as libc::c_int;
    let count = unsafe { libc::proc_listchildpids(pid, buf.as_mut_ptr().cast(), bytes) };
    if count <= 0 {
        return Vec::new();
    }
    let n = (count as usize).min(buf.len());
    buf[..n].iter().copied().filter(|&p| p > 0).collect()
}

#[cfg(target_os = "linux")]
fn read_proc_info(pid: i32) -> Option<ProcInfo> {
    let comm = std::fs::read_to_string(format!("/proc/{pid}/comm"))
        .ok()
        .and_then(|raw| {
            let trimmed = raw.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_string())
        });
    let fallback_path = std::fs::read_link(format!("/proc/{pid}/exe"))
        .ok()
        .and_then(|link| {
            let path = link.to_string_lossy().into_owned();
            let cleaned = path.strip_suffix(" (deleted)").unwrap_or(&path).to_string();
            (!cleaned.is_empty()).then_some(cleaned)
        });
    let argv = std::fs::read(format!("/proc/{pid}/cmdline"))
        .ok()
        .map(|raw| {
            let mut parts: Vec<String> = raw
                .split(|&b| b == 0)
                .take(17)
                .map(|s| String::from_utf8_lossy(s).into_owned())
                .collect();
            while parts.last().is_some_and(|s| s.is_empty()) {
                parts.pop();
            }
            parts.truncate(16);
            parts
        })
        .unwrap_or_default();
    if comm.is_none() && fallback_path.is_none() && argv.is_empty() {
        return None;
    }
    Some(ProcInfo {
        argv,
        exec_path: None,
        fallback_path,
        comm,
    })
}

#[cfg(target_os = "linux")]
fn child_pids(pid: i32) -> Vec<i32> {
    if pid <= 0 {
        return Vec::new();
    }
    let Ok(tasks) = std::fs::read_dir(format!("/proc/{pid}/task")) else {
        return Vec::new();
    };
    let mut children = Vec::new();
    for entry in tasks.flatten() {
        let Ok(raw) = std::fs::read_to_string(entry.path().join("children")) else {
            continue;
        };
        for token in raw.split_whitespace() {
            if let Ok(child) = token.parse::<i32>()
                && child > 0
                && !children.contains(&child)
            {
                children.push(child);
            }
        }
    }
    children
}

///
///
pub fn cwd(pid: i32) -> Option<PathBuf> {
    if pid <= 0 {
        return None;
    }
    resolve_cwd(pid).filter(|p| p.is_absolute())
}

#[cfg(target_os = "macos")]
fn resolve_cwd(pid: i32) -> Option<PathBuf> {
    use std::os::unix::ffi::OsStrExt;
    let mut info: libc::proc_vnodepathinfo = unsafe { std::mem::zeroed() };
    let size = std::mem::size_of::<libc::proc_vnodepathinfo>() as i32;
    let written = unsafe {
        libc::proc_pidinfo(
            pid,
            libc::PROC_PIDVNODEPATHINFO,
            0,
            (&mut info as *mut libc::proc_vnodepathinfo).cast(),
            size,
        )
    };
    if written != size {
        return None;
    }
    let raw: &[libc::c_char] = unsafe {
        std::slice::from_raw_parts(info.pvi_cdir.vip_path.as_ptr().cast(), libc::MAXPATHLEN as usize)
    };
    let bytes: Vec<u8> = raw
        .iter()
        .take_while(|&&c| c != 0)
        .map(|&c| c as u8)
        .collect();
    if bytes.is_empty() {
        return None;
    }
    Some(PathBuf::from(std::ffi::OsStr::from_bytes(&bytes)))
}

#[cfg(target_os = "linux")]
fn resolve_cwd(pid: i32) -> Option<PathBuf> {
    let link = std::fs::read_link(format!("/proc/{pid}/cwd")).ok()?;
    if link.to_string_lossy().ends_with(" (deleted)") {
        return None;
    }
    Some(link)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::Path;

    fn resolve_from_argv(
        argv: &[&str],
        exec_path: Option<&str>,
        fallback_path: Option<&str>,
    ) -> Option<String> {
        let args: Vec<String> = argv.iter().map(|s| (*s).to_string()).collect();
        if let Some(agent) = known_agent_from_argv(&args, exec_path, fallback_path) {
            return Some(agent.to_string());
        }
        args.first()
            .and_then(|s| clean_name(s))
            .or_else(|| exec_path.and_then(clean_name))
            .or_else(|| fallback_path.and_then(clean_name))
            .map(str::to_string)
    }

    #[test]
    fn our_own_pid_resolves_to_the_test_binary() {
        let me = program_name(std::process::id() as i32).expect("自己的进程名总该拿得到");
        assert!(me.starts_with("texo_session"), "拿到的是 {me}");
    }

    ///
    #[test]
    fn the_name_never_carries_a_path() {
        let me = program_name(std::process::id() as i32).unwrap();
        assert!(!me.contains('/'), "拿到的是一整条路径：{me}");
    }

    #[test]
    fn a_dead_pid_yields_none_instead_of_panicking() {
        assert_eq!(program_name(999_999), None);
    }

    #[test]
    fn nonsense_pids_are_refused() {
        assert_eq!(program_name(0), None);
        assert_eq!(program_name(-1), None);
    }

    #[test]
    fn our_own_cwd_is_what_the_process_thinks_it_is() {
        let mine = std::env::current_dir().unwrap();
        assert_eq!(cwd(std::process::id() as i32), Some(mine));
    }

    #[test]
    fn a_dead_pid_has_no_cwd() {
        assert_eq!(cwd(999_999), None);
        assert_eq!(cwd(0), None);
        assert_eq!(cwd(-1), None);
    }

    #[test]
    fn resolves_versioned_script_wrapper_and_login_shell_argv() {
        // Native Claude symlink and direct versioned binary path.
        assert_eq!(
            resolve_from_argv(
                &["claude", "--dangerously-skip-permissions"],
                Some("/Users/u/.local/share/claude/versions/2.1.339"),
                Some("/Users/u/.local/share/claude/versions/2.1.339"),
            ).as_deref(),
            Some("claude")
        );
        assert_eq!(
            resolve_from_argv(
                &["/Users/u/.local/share/claude/versions/2.1.339"],
                Some("/Users/u/.local/share/claude/versions/2.1.339"),
                Some("/Users/u/.local/share/claude/versions/2.1.339"),
            ).as_deref(),
            Some("claude")
        );

        // npm / bun / python / launcher invocations.
        assert_eq!(
            resolve_from_argv(&["node", "/opt/lib/node_modules/@openai/codex/bin/codex.js"], None, None).as_deref(),
            Some("codex")
        );
        assert_eq!(
            resolve_from_argv(&["node", "/opt/lib/node_modules/@anthropic-ai/claude-code/cli.js"], None, None).as_deref(),
            Some("claude")
        );
        assert_eq!(
            resolve_from_argv(&["node", "/opt/lib/node_modules/@earendil-works/pi-coding-agent/dist/cli.js"], None, None).as_deref(),
            Some("pi")
        );
        assert_eq!(
            resolve_from_argv(&["node", "/opt/lib/node_modules/@deepseek-harness-tui/dsh-tui/bin/dsh-tui.js"], None, None).as_deref(),
            Some("dsh-tui")
        );
        assert_eq!(
            resolve_from_argv(&["node", "/Users/u/.minimax-code/releases/0.8.3/cli.js"], None, None).as_deref(),
            Some("mcode")
        );
        assert_eq!(
            resolve_from_argv(&["bun", "run", "/opt/lib/node_modules/opencode/bin/opencode.js"], None, None).as_deref(),
            Some("opencode")
        );
        assert_eq!(
            resolve_from_argv(&["node", "/opt/bin/grok"], None, None).as_deref(),
            Some("grok")
        );
        assert_eq!(
            resolve_from_argv(&["Python", "/opt/venv/bin/kimi"], None, None).as_deref(),
            Some("kimi")
        );
        assert_eq!(
            resolve_from_argv(&["python3", "-m", "kimi_cli"], None, None).as_deref(),
            Some("kimi")
        );
        assert_eq!(
            resolve_from_argv(&["/usr/bin/env", "FOO=1", "node", "/opt/lib/node_modules/@openai/codex/bin/codex.js"], None, None).as_deref(),
            Some("codex")
        );
        assert_eq!(
            resolve_from_argv(&["npx", "-y", "@openai/codex"], None, None).as_deref(),
            Some("codex")
        );
        assert_eq!(
            resolve_from_argv(&["uvx", "kimi-cli"], None, None).as_deref(),
            Some("kimi")
        );
        assert_eq!(
            resolve_from_argv(&["pi", "", ""], Some("/usr/local/bin/node"), None).as_deref(),
            Some("pi")
        );
        for (sub, expected) in [
            ("minimax-tui", "mcode"),
            ("deepseek-tui", "dsh-tui"),
            ("kimi-tui", "kimi"),
            ("grok-tui", "grok"),
        ] {
            assert_eq!(
                resolve_from_argv(&["/Applications/Texo.app/Contents/MacOS/texo", sub], None, None).as_deref(),
                Some(expected)
            );
        }

        // Login shells strip leading '-'.
        assert_eq!(resolve_from_argv(&["-zsh"], Some("/bin/zsh"), None).as_deref(), Some("zsh"));
        assert_eq!(resolve_from_argv(&["-bash"], Some("/bin/bash"), None).as_deref(), Some("bash"));

        // False-positive guards.
        assert_eq!(resolve_from_argv(&["git", "commit", "-m", "claude"], None, None).as_deref(), Some("git"));
        assert_eq!(resolve_from_argv(&["node", "server.js", "--agent", "claude"], None, None).as_deref(), Some("node"));
        assert_eq!(resolve_from_argv(&["node", "-e", "claude"], None, None).as_deref(), Some("node"));
        assert_eq!(resolve_from_argv(&["python3", "-I", "monitor.py", "--tool", "claude"], None, None).as_deref(), Some("python3"));
        assert_eq!(resolve_from_argv(&["python3", "-c", "claude"], None, None).as_deref(), Some("python3"));
        assert_eq!(resolve_from_argv(&["python3", "pi.py"], None, None).as_deref(), Some("python3"));
        assert_eq!(resolve_from_argv(&["sh", "-c", "echo claude"], None, None).as_deref(), Some("sh"));
        assert_eq!(resolve_from_argv(&["texo", "claude-tmux-app", "--attach", "x"], None, None).as_deref(), Some("texo"));
    }

    #[test]
    fn descendant_walk_respects_same_pgid_and_depth_bounds() {
        let found = find_foreground_descendant_agent_with(
            10,
            |pid| match pid {
                10 => vec![11, 12],
                12 => vec![13],
                _ => vec![],
            },
            |child, leader| child != 11 && leader == 10,
            |pid| match pid {
                11 | 13 => Some("claude"),
                _ => None,
            },
        );
        assert_eq!(found, Some("claude"));

        let isolated = find_foreground_descendant_agent_with(
            10,
            |pid| if pid == 10 { vec![11] } else { vec![] },
            |_, _| false,
            |_| Some("claude"),
        );
        assert_eq!(isolated, None);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn parse_procargs2_extracts_exec_path_and_argv() {
        let mut buf = Vec::new();
        buf.extend_from_slice(&2i32.to_ne_bytes());
        buf.extend_from_slice(b"/tmp/versions/2.1.339\0\0\0");
        buf.extend_from_slice(b"/tmp/bin/claude\0--model\0");
        let (exec, argv) = parse_procargs2(&buf).unwrap();
        assert_eq!(exec.as_deref(), Some("/tmp/versions/2.1.339"));
        assert_eq!(argv, vec!["/tmp/bin/claude", "--model"]);
    }

    fn sleep_binary() -> Option<&'static str> {
        ["/bin/sleep", "/usr/bin/sleep"]
            .into_iter()
            .find(|p| Path::new(p).exists())
    }

    fn symlink(target: impl AsRef<Path>, link: impl AsRef<Path>) {
        #[cfg(unix)]
        std::os::unix::fs::symlink(target, link).unwrap();
    }

    #[test]
    fn symlink_chain_to_versioned_binary_reports_symlink_name() {
        let Some(sleep_bin) = sleep_binary() else {
            return;
        };
        let dir = tempfile::tempdir().unwrap();
        let versions = dir.path().join("versions");
        std::fs::create_dir(&versions).unwrap();
        let target = versions.join("2.1.339");
        symlink(sleep_bin, &target);
        let claude = dir.path().join("claude");
        symlink(&target, &claude);

        let mut cmd = std::process::Command::new(&claude);
        cmd.arg("10");
        unsafe {
            use std::os::unix::process::CommandExt;
            cmd.pre_exec(|| rustix::process::setpgid(None, None).map_err(Into::into));
        }
        let mut child = cmd.spawn().unwrap();
        let result = program_name(child.id() as i32);
        let _ = child.kill();
        let _ = child.wait();
        assert_eq!(result.as_deref(), Some("claude"));
    }

    #[test]
    fn foreground_wrapper_discovers_same_pgid_child_agent() {
        let Some(sleep_bin) = sleep_binary() else {
            return;
        };
        let dir = tempfile::tempdir().unwrap();
        let claude = dir.path().join("claude");
        symlink(sleep_bin, &claude);

        let mut cmd = std::process::Command::new("/bin/sh");
        // Two statements prevent shells from tail-execing the child away.
        cmd.args(["-c", &format!("{} 10; echo done", texo_proto::sh_quote(&claude.to_string_lossy()))]);
        unsafe {
            use std::os::unix::process::CommandExt;
            cmd.pre_exec(|| rustix::process::setpgid(None, None).map_err(Into::into));
        }
        let mut child = cmd.spawn().unwrap();
        let pid = child.id() as i32;
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        let mut seen = None;
        while std::time::Instant::now() < deadline {
            seen = program_name(pid);
            if seen.as_deref() == Some("claude") {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let _ = rustix::process::kill_process_group(
            Pid::from_raw(pid).unwrap(),
            rustix::process::Signal::KILL,
        );
        let _ = child.kill();
        let _ = child.wait();
        assert_eq!(seen.as_deref(), Some("claude"));
    }

    #[test]
    fn background_child_in_different_pgid_does_not_leak_agent_to_parent() {
        let Some(sleep_bin) = sleep_binary() else {
            return;
        };
        let Ok(python) = std::process::Command::new("python3").arg("--version").output() else {
            return;
        };
        if !python.status.success() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let claude = dir.path().join("claude");
        symlink(sleep_bin, &claude);
        let ready = dir.path().join("bg.pid");

        let mut cmd = std::process::Command::new("/bin/sh");
        cmd.args([
            "-c",
            "python3 -c 'import os, subprocess, sys, time; p = subprocess.Popen([sys.argv[1], \"10\"], preexec_fn=os.setpgrp); open(sys.argv[2], \"w\").write(str(p.pid)); time.sleep(10)' \"$1\" \"$2\"; echo done",
            "sh",
            &claude.to_string_lossy(),
            &ready.to_string_lossy(),
        ]);
        unsafe {
            use std::os::unix::process::CommandExt;
            cmd.pre_exec(|| rustix::process::setpgid(None, None).map_err(Into::into));
        }
        let mut child = cmd.spawn().unwrap();
        let parent_pid = child.id() as i32;
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        let mut bg_pid = None;
        while std::time::Instant::now() < deadline {
            if let Ok(raw) = std::fs::read_to_string(&ready)
                && let Ok(parsed) = raw.trim().parse::<i32>()
            {
                bg_pid = Some(parsed);
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let parent_name = program_name(parent_pid);
        let bg_name = bg_pid.and_then(program_name);
        if let Some(bg) = bg_pid.and_then(Pid::from_raw) {
            let _ = rustix::process::kill_process(bg, rustix::process::Signal::KILL);
        }
        let _ = rustix::process::kill_process_group(
            Pid::from_raw(parent_pid).unwrap(),
            rustix::process::Signal::KILL,
        );
        let _ = child.kill();
        let _ = child.wait();
        assert!(bg_pid.is_some(), "background helper did not start");
        assert_eq!(bg_name.as_deref(), Some("claude"));
        assert_ne!(parent_name.as_deref(), Some("claude"));
    }
}
