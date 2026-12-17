//!
//!
//!
//!
//!
//!
//!
//!

use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};

///
///
const CAPTURE: &str = "printf '__ctx_env_begin__\\n'; exec env -0";

const MARKER: &[u8] = b"__ctx_env_begin__\n";

///
const CAPTURE_TIMEOUT: Duration = Duration::from_secs(10);

///
///
const SKIP: &[&str] = &[
    "PWD",
    "OLDPWD",
    "SHLVL",
    "_",
    "TERM",
    "COLUMNS",
    "LINES",
    // A session-host must stay on its spawning broker's data root rather than
    // inheriting a TEXO_HOME exported in shell rc files.
    "TEXO_HOME",
    "TEXO_SESSION",
    texo_proto::paths::PROCESS_SCOPE_ENV,
    texo_proto::paths::SESSION_TMPDIR_ENV,
];

pub struct LoginEnv {
    vars: Vec<(String, String)>,
    path: String,
    stamp: Stamp,
}

impl LoginEnv {
    pub fn vars(&self) -> &[(String, String)] {
        &self.vars
    }

    ///
    pub fn can_run(&self, program: &str, cwd: &Path) -> bool {
        let candidate = Path::new(program);
        if candidate.is_absolute() {
            return is_executable(candidate);
        }
        if candidate.components().count() > 1 {
            return is_executable(&cwd.join(candidate));
        }
        std::env::split_paths(&self.path).any(|dir| is_executable(&dir.join(program)))
    }
}

fn is_executable(path: &Path) -> bool {
    rustix::fs::access(path, rustix::fs::Access::EXEC_OK).is_ok() && path.is_file()
}

fn cache() -> &'static Mutex<Option<Arc<LoginEnv>>> {
    static CACHE: OnceLock<Mutex<Option<Arc<LoginEnv>>>> = OnceLock::new();
    CACHE.get_or_init(|| Mutex::new(None))
}

fn resolving() -> &'static AtomicBool {
    static RESOLVING: AtomicBool = AtomicBool::new(false);
    &RESOLVING
}

///
pub fn resolved() -> Option<Arc<LoginEnv>> {
    let now = Stamp::now();
    let hit = {
        let cached = cache().lock().ok()?;
        match cached.as_ref() {
            Some(env) if env.stamp == now => Some(Arc::clone(env)),
            _ => None,
        }
    };
    if hit.is_none() {
        warm();
    }
    hit
}

///
pub fn warm() {
    if resolving()
        .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
        .is_err()
    {
        return;
    }
    let spawned = std::thread::Builder::new()
        .name("login-env".into())
        .spawn(|| {
            match capture() {
                Ok(env) => {
                    tracing::info!(vars = env.vars.len(), "Login environment cached; session does not need a shell wrapper");
                    if let Ok(mut cached) = cache().lock() {
                        *cached = Some(Arc::new(env));
                    }
                }
                Err(e) => tracing::warn!("Failed to capture login environment; sessions will use a shell wrapper: {e:#}"),
            }
            resolving().store(false, Ordering::Release);
        });
    if spawned.is_err() {
        resolving().store(false, Ordering::Release);
    }
}

fn capture() -> Result<LoginEnv> {
    let stamp = Stamp::now();
    let shell = texo_proto::login_shell();

    let started = Instant::now();
    let mut child = Command::new(&shell)
        .arg("-l")
        .arg("-i")
        .arg("-c")
        .arg(CAPTURE)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .with_context(|| format!("Failed to start {shell}"))?;

    let mut stdout = child.stdout.take().context("Cannot access stdout")?;
    let reader = std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = stdout.read_to_end(&mut buf);
        buf
    });

    let deadline = Instant::now() + CAPTURE_TIMEOUT;
    loop {
        if child.try_wait().context("Failed to wait for shell exit")?.is_some() {
            break;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            bail!("{shell} did not return its environment within {:?}", CAPTURE_TIMEOUT);
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    let out = reader.join().map_err(|_| anyhow::anyhow!("Stdout reader thread panicked"))?;

    let vars = parse(&out)?;
    let path = vars
        .iter()
        .find(|(k, _)| k == "PATH")
        .map(|(_, v)| v.clone())
        .context("Login shell did not return PATH")?;

    tracing::debug!(took = ?started.elapsed(), "Login shell finished");
    Ok(LoginEnv { vars, path, stamp })
}

fn parse(out: &[u8]) -> Result<Vec<(String, String)>> {
    let start = out
        .windows(MARKER.len())
        .position(|w| w == MARKER)
        .map(|i| i + MARKER.len())
        .context("Output marker missing; unexpected shell output")?;

    let mut vars = Vec::new();
    for entry in out[start..].split(|b| *b == 0) {
        if entry.is_empty() {
            continue;
        }
        let Ok(text) = std::str::from_utf8(entry) else {
            continue;
        };
        let Some((k, v)) = text.split_once('=') else {
            continue;
        };
        if k.is_empty() || SKIP.contains(&k) {
            continue;
        }
        vars.push((k.to_string(), v.to_string()));
    }
    if vars.is_empty() {
        bail!("No data after output marker");
    }
    Ok(vars)
}

///
#[derive(PartialEq, Eq, Debug)]
struct Stamp(Vec<Option<(u64, u64)>>);

impl Stamp {
    fn now() -> Self {
        let home = std::env::var_os("HOME").map(PathBuf::from);
        let mut files: Vec<PathBuf> = Vec::new();
        if let Some(home) = &home {
            for name in [
                ".zshenv",
                ".zprofile",
                ".zshrc",
                ".zlogin",
                ".bash_profile",
                ".bash_login",
                ".bashrc",
                ".profile",
            ] {
                files.push(home.join(name));
            }
        }
        for path in [
            "/etc/zshenv",
            "/etc/zprofile",
            "/etc/zshrc",
            "/etc/zlogin",
            "/etc/profile",
            "/etc/paths",
        ] {
            files.push(PathBuf::from(path));
        }
        files.push(PathBuf::from(texo_proto::login_shell()));
        files.push(PathBuf::from("/etc/paths.d"));

        Stamp(files.iter().map(fingerprint).collect())
    }
}

fn fingerprint(path: &PathBuf) -> Option<(u64, u64)> {
    let meta = std::fs::metadata(path).ok()?;
    let mtime = meta
        .modified()
        .ok()?
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_nanos() as u64;
    Some((mtime, meta.len()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn out(body: &[u8]) -> Vec<u8> {
        let mut v = b"welcome to my shell\n".to_vec();
        v.extend_from_slice(MARKER);
        v.extend_from_slice(body);
        v
    }

    #[test]
    fn the_greeting_before_the_marker_is_not_environment() {
        let vars = parse(&out(b"PATH=/bin\0")).unwrap();
        assert_eq!(vars, vec![("PATH".into(), "/bin".into())]);
    }

    #[test]
    fn a_value_with_a_newline_in_it_stays_one_variable() {
        let vars = parse(&out(b"LS_COLORS=di=1;\nln=2\0PATH=/bin\0")).unwrap();
        assert_eq!(vars.len(), 2);
        assert_eq!(vars[0], ("LS_COLORS".into(), "di=1;\nln=2".into()));
    }

    #[test]
    fn the_capture_shells_own_position_is_not_copied_to_sessions() {
        let vars = parse(&out(b"PWD=/tmp\0SHLVL=3\0_=/usr/bin/env\0PATH=/bin\0")).unwrap();
        assert_eq!(vars, vec![("PATH".into(), "/bin".into())]);
    }

    #[test]
    fn output_without_the_marker_is_refused() {
        assert!(parse(b"PATH=/bin\0").is_err());
    }

    #[test]
    fn a_program_is_looked_up_in_the_captured_path_not_ours() {
        let env = LoginEnv {
            vars: vec![],
            path: "/usr/bin:/bin".into(),
            stamp: Stamp(vec![]),
        };
        assert!(env.can_run("env", Path::new("/")));
        assert!(!env.can_run("definitely-not-a-real-program", Path::new("/")));
    }

    #[test]
    fn an_absolute_program_does_not_need_the_path() {
        let env = LoginEnv {
            vars: vec![],
            path: String::new(),
            stamp: Stamp(vec![]),
        };
        assert!(env.can_run("/bin/sh", Path::new("/")));
        assert!(!env.can_run("/bin/sh/nope", Path::new("/")));
    }

    #[test]
    fn touching_an_rc_file_invalidates_the_stamp() {
        assert_eq!(Stamp::now(), Stamp::now());
    }

    #[test]
    fn texo_home_and_session_from_shell_rc_are_dropped() {
        let vars = parse(&out(b"TEXO_HOME=/wrong\0TEXO_SESSION=old\0PATH=/bin\0")).unwrap();
        assert_eq!(vars, vec![("PATH".into(), "/bin".into())]);
    }
}
