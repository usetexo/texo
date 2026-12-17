//!
//!

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use crate::id::SessionId;

pub const SUN_PATH_MAX: usize = 104;

/// Dedicated environment variable tagging every process tree spawned inside a ctx
/// session so archive/delete can terminate escaped background processes (e.g. dev
/// servers) without relying on `TEXO_SESSION` (which some adapters strip to avoid
/// duplicate hook reports).
pub const PROCESS_SCOPE_ENV: &str = "TEXO_PROCESS_SCOPE";

/// Dedicated environment variable pointing to this session's ephemeral scratch
/// directory (`$TEXO_HOME/tmp/<session>`), cleaned automatically on archive/delete.
pub const SESSION_TMPDIR_ENV: &str = "TEXO_SESSION_TMPDIR";

/// Deterministic per-root + per-session process-scope token.
pub fn process_scope_for(root: &Path, session: &str) -> String {
    let canonical = root.canonicalize().unwrap_or_else(|_| root.to_path_buf());
    let root_tag = snapshot_key(&canonical.to_string_lossy());
    format!("texo-scope:{root_tag}:{session}")
}

/// Process-scope token for the active `$TEXO_HOME`.
pub fn process_scope(session: &str) -> String {
    process_scope_for(&root(), session)
}

/// Per-session ephemeral scratch directory (`$TEXO_HOME/tmp/<session>`).
pub fn session_tmp_dir(session: &str) -> PathBuf {
    session_tmp_dir_in(&root(), session)
}

pub fn session_tmp_dir_in(root: &Path, session: &str) -> PathBuf {
    root.join("tmp").join(session)
}

/// Per-session agent panel state directory (`$TEXO_HOME/agents/<session>`).
pub fn agent_dir(session: &str) -> PathBuf {
    root().join("agents").join(session)
}

/// Per-session host log file (`$TEXO_HOME/log/s-<session>.log`).
pub fn session_log(session: &str) -> PathBuf {
    log_dir().join(format!("s-{session}.log"))
}

/// Default root directory for native isolated workspaces (`$TEXO_HOME/sandboxes`).
pub fn sandboxes_dir() -> PathBuf {
    root().join("sandboxes")
}

/// Default soft-trash directory for `$TEXO_HOME`-hosted sandboxes (`$TEXO_HOME/trash`).
pub fn trash_dir() -> PathBuf {
    root().join("trash")
}

pub fn normalize_home_name(raw: Option<&str>) -> &str {
    match raw.map(str::trim) {
        Some(name) if !name.is_empty() && !name.contains('/') && name != "." && name != ".." => {
            name
        }
        _ => ".texo",
    }
}

/// Default directory leaf under `$HOME` when `TEXO_HOME` is unset.
pub fn default_home_name() -> &'static str {
    normalize_home_name(option_env!("TEXO_DEFAULT_HOME_NAME"))
}

pub fn root() -> PathBuf {
    resolve_root_with_leaf(
        std::env::var_os("TEXO_HOME"),
        std::env::var_os("HOME"),
        default_home_name(),
    )
}

#[cfg(test)]
fn resolve_root(texo_home: Option<OsString>, home: Option<OsString>) -> PathBuf {
    resolve_root_with_leaf(texo_home, home, ".texo")
}

fn resolve_root_with_leaf(
    texo_home: Option<OsString>,
    home: Option<OsString>,
    leaf: &str,
) -> PathBuf {
    if let Some(dir) = texo_home {
        if !dir.is_empty() {
            return PathBuf::from(dir);
        }
    }
    home.filter(|h| !h.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
        .join(normalize_home_name(Some(leaf)))
}

/// Returns `TEXO_HOME` to propagate to child processes when explicitly set or when
/// this binary uses a non-default edition root (such as `.texo-dev`), avoiding
/// polluting user shells under the standard `.texo` edition.
pub fn propagated_home() -> Option<PathBuf> {
    propagated_home_with(
        std::env::var_os("TEXO_HOME"),
        std::env::var_os("HOME"),
        default_home_name(),
    )
}

fn propagated_home_with(
    texo_home: Option<OsString>,
    home: Option<OsString>,
    leaf: &str,
) -> Option<PathBuf> {
    if texo_home.as_ref().is_some_and(|dir| !dir.is_empty())
        || normalize_home_name(Some(leaf)) != ".texo"
    {
        Some(resolve_root_with_leaf(texo_home, home, leaf))
    } else {
        None
    }
}

pub fn run_dir() -> PathBuf {
    root().join("run")
}

pub fn broker_socket() -> PathBuf {
    run_dir().join("broker.sock")
}

pub fn session_socket(id: &SessionId) -> PathBuf {
    session_socket_in(&run_dir(), id)
}

///
///
pub fn tmux_socket(tag: &str) -> PathBuf {
    run_dir().join(format!("tmux-{tag}.sock"))
}

pub fn session_socket_in(run_dir: &Path, id: &SessionId) -> PathBuf {
    run_dir.join(format!("s-{id}.sock"))
}

/// A host writes this only when deliberately retiring. A missing marker after
/// a lost socket means the host crashed (or the machine stopped).
pub fn session_exit_in(run_dir: &Path, id: &SessionId) -> PathBuf {
    session_socket_in(run_dir, id).with_extension("exit")
}

///
///
pub fn remote_socket(name: &str) -> PathBuf {
    remote_socket_in(&run_dir(), name)
}

pub fn remote_socket_in(run_dir: &Path, name: &str) -> PathBuf {
    run_dir.join(format!("r-{name}.sock"))
}

/// Agent operations multiplexed over the remote's existing stdio transport.
/// The shorter extension keeps the same Unix socket path length limit.
pub fn remote_agent_socket(name: &str) -> PathBuf {
    remote_socket(name).with_extension("agt")
}

/// Read-only RPCs multiplexed over the broker's existing authenticated transport.
pub fn remote_request_socket(name: &str) -> PathBuf {
    remote_socket(name).with_extension("rpc")
}

pub fn state_file() -> PathBuf {
    root().join("state.json")
}

///
///
pub fn machine_id() -> Option<String> {
    let raw = std::fs::read_to_string(root().join("machine-id")).ok()?;
    let trimmed = raw.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

/// Layout register owners use the Mac's relay identity, not its UUID or the
/// placeholder `local`. Resolve against the supplied replica root; a CLI
/// fallback may be serving a different root from the process environment.
pub fn layout_machine_in(root: &Path) -> String {
    let machine_id = std::fs::read_to_string(root.join("machine-id")).ok();
    resolve_layout_machine(machine_id.as_deref())
}

fn resolve_layout_machine(machine_id: Option<&str>) -> String {
    if let Some(id) = machine_id.map(str::trim).filter(|id| !id.is_empty()) {
        // Same contract as TexoCore.MachineIdentity.relayName(id:).
        let short: String = id
            .chars()
            .filter(char::is_ascii_alphanumeric)
            .take(12)
            .collect();
        return format!("mac-{short}");
    }
    // Core-only roots have no Mac machine-id; retain their existing namespace.
    "local".to_string()
}

///
pub fn remotes_file() -> PathBuf {
    root().join("remotes.json")
}

///
pub fn pending_hooks_dir() -> PathBuf {
    root().join("pending-hooks")
}

pub fn log_dir() -> PathBuf {
    root().join("log")
}

pub fn check_socket_path(path: &Path) -> Result<(), String> {
    let len = path.as_os_str().as_encoded_bytes().len();
    if len >= SUN_PATH_MAX {
        return Err(format!(
            "Socket path is {len} bytes, exceeding the sun_path limit of {SUN_PATH_MAX}: {}",
            path.display()
        ));
    }
    Ok(())
}

pub fn snapshots_dir(session: &str) -> PathBuf {
    root().join("snapshots").join(session)
}

pub fn snapshot_key(absolute_path: &str) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in absolute_path.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    format!("{hash:016x}")
}

#[cfg(test)]
mod tests {
    #[test]
    fn layout_machine_matches_swift_relay_identity_and_preserves_core_namespace() {
        assert_eq!(
            super::resolve_layout_machine(Some(" 00000000-0002-4000-8000-000000000002\n")),
            "mac-000000000002"
        );
        assert_eq!(
            super::resolve_layout_machine(Some("AB_12-Ωcd")),
            "mac-AB12cd"
        );
        assert_eq!(super::resolve_layout_machine(Some(" \n")), "local");
        assert_eq!(super::resolve_layout_machine(None), "local");
    }

    ///
    #[test]
    fn stable_path_keys_remain_compatible_with_existing_data() {
        assert_eq!(snapshot_key("/Users/x/proj/app.swift"), "52f7e604a6bf08d0");
        assert_eq!(snapshot_key(""), "cbf29ce484222325");
    }

    use super::*;

    #[test]
    fn texo_home_wins_over_home() {
        let got = resolve_root(Some("/tmp/explicit".into()), Some("/Users/x".into()));
        assert_eq!(got, PathBuf::from("/tmp/explicit"));
    }

    #[test]
    fn without_texo_home_the_root_hangs_off_home() {
        let got = resolve_root(None, Some("/Users/x".into()));
        assert_eq!(got, PathBuf::from("/Users/x/.texo"));
        let internal = resolve_root_with_leaf(None, Some("/Users/x".into()), ".texo-dev");
        assert_eq!(internal, PathBuf::from("/Users/x/.texo-dev"));
        let overridden = resolve_root_with_leaf(
            Some("/tmp/probe".into()),
            Some("/Users/x".into()),
            ".texo-dev",
        );
        assert_eq!(overridden, PathBuf::from("/tmp/probe"));
        assert_eq!(normalize_home_name(Some("../bad")), ".texo");
        assert_eq!(normalize_home_name(Some("  ")), ".texo");
    }

    #[test]
    fn a_missing_home_still_yields_a_usable_root() {
        assert_eq!(resolve_root(None, None), PathBuf::from("/tmp/.texo"));
    }

    #[test]
    fn session_socket_paths_fit_in_sun_path_for_a_realistic_home() {
        let run = resolve_root(None, Some("/Users/somebodywithalongishname".into())).join("run");
        let p = session_socket_in(&run, &SessionId::from_raw("a3f9k2"));
        assert!(
            check_socket_path(&p).is_ok(),
            "{} 放不下：{} 字节",
            p.display(),
            p.as_os_str().as_encoded_bytes().len()
        );
    }

    #[test]
    fn a_remote_socket_fits_in_sun_path_even_with_the_longest_allowed_name() {
        let run = resolve_root(None, Some("/Users/somebodywithalongishname".into())).join("run");
        let name = "x".repeat(crate::remote::MAX_REMOTE_NAME);
        let p = remote_socket_in(&run, &name);
        assert!(
            check_socket_path(&p).is_ok(),
            "{} 放不下：{} 字节",
            p.display(),
            p.as_os_str().as_encoded_bytes().len()
        );
    }

    #[test]
    fn overlong_paths_are_rejected_with_a_readable_message() {
        let long = PathBuf::from("/tmp").join("x".repeat(120));
        let err = check_socket_path(&long).unwrap_err();
        assert!(err.contains("sun_path"), "错误信息得说清是什么问题: {err}");
    }

    #[test]
    fn propagated_home_omits_default_texo_and_preserves_custom_or_dev_editions() {
        assert_eq!(propagated_home_with(None, Some("/Users/x".into()), ".texo"), None);
        assert_eq!(
            propagated_home_with(Some("".into()), Some("/Users/x".into()), ".texo"),
            None
        );
        assert_eq!(
            propagated_home_with(None, Some("/Users/x".into()), ".texo-dev"),
            Some(PathBuf::from("/Users/x/.texo-dev"))
        );
        assert_eq!(
            propagated_home_with(Some("".into()), Some("/Users/x".into()), ".texo-dev"),
            Some(PathBuf::from("/Users/x/.texo-dev"))
        );
        assert_eq!(
            propagated_home_with(Some("/tmp/custom".into()), Some("/Users/x".into()), ".texo"),
            Some(PathBuf::from("/tmp/custom"))
        );
        assert_eq!(
            propagated_home_with(
                Some("/tmp/custom".into()),
                Some("/Users/x".into()),
                ".texo-dev",
            ),
            Some(PathBuf::from("/tmp/custom"))
        );
    }
}
