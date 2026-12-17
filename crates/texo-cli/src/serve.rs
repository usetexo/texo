//!
//!
//!
//!
//!
//!
//!
//!
//!
//!

use std::net::SocketAddr;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use futures_util::future::join_all;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream, UnixStream};

const PAGE: &str = include_str!("serve.html");

#[path = "serve_input_transport.rs"]
mod input_transport;

///
///
const HELLO_TIMEOUT: Duration = Duration::from_secs(2);

const LIST_TIMEOUT: Duration = Duration::from_secs(5);

///
///
///
///
pub const SERVE_FEATURES: &[&str] =
    &[
    "runtime_read", "runtime_attach", "agent_io", "tree", "icon", "programs", "stdio", "terminal", "layout_write", "layout_transactions", "layout_fences", "files", "settings",
    "agent_snapshots", "file_bytes", "temporary", "ping", "tag_colors", "file_chunks",
    "layout_preferences", "layout_place_node", "layout_delete_folder_tree", "view_machine", "schedules", "archives",
    "view_archived", "archives_pages",
];

pub(crate) const VIEW_BUDGET: usize = texo_proto::stdio::MAX_PAYLOAD - 64 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct ViewOptions {
    pub(crate) archived: bool,
}

impl Default for ViewOptions {
    fn default() -> Self {
        Self { archived: true }
    }
}

impl ViewOptions {
    pub(crate) fn from_query(query: &str) -> Self {
        Self { archived: query_value(query, "archived").as_deref() != Some("0") }
    }
}

pub struct Serve {
    token: String,
    run_dir: PathBuf,
    uploads: Arc<crate::agent_input_upload::Uploads>,
}

pub(crate) fn parse_token_arg(raw: &str) -> std::result::Result<String, String> {
    validate_token(raw).map_err(|e| e.to_string())
}

fn validate_token(raw: &str) -> Result<String> {
    if raw.trim().is_empty() {
        bail!("Pairing token must not be empty or whitespace");
    }
    if raw.chars().any(|c| c.is_whitespace() || c.is_control()) {
        bail!("Pairing token must not contain whitespace or control characters");
    }
    Ok(raw.to_string())
}

fn resolve_token(run_dir: &Path, explicit: Option<String>) -> Result<(String, Option<PathBuf>)> {
    match explicit {
        Some(t) => Ok((validate_token(&t)?, None)),
        None => {
            let path = run_dir.join("serve-token");
            let token = load_or_make_token(run_dir)?;
            Ok((token, Some(path)))
        }
    }
}

fn startup_lines(
    addr: SocketAddr,
    token: &str,
    token_path: Option<&Path>,
    machine_list: &[String],
    show_token: bool,
) -> Vec<String> {
    let mut lines = Vec::with_capacity(3);
    if show_token {
        lines.push(format!("texo serve is listening at http://{addr}/?t={token}"));
    } else {
        lines.push(format!("texo serve is listening at http://{addr}/"));
        match token_path {
            Some(path) => lines.push(format!(
                "Pairing token stored in {} (pass --show-token to print the pairing URL)",
                path.display()
            )),
            None => lines.push(
                "Pairing token configured via --token (pass --show-token to print the pairing URL)"
                    .to_string(),
            ),
        }
    }
    lines.push(format!("Machine: {}", machine_list.join(" ")));
    lines
}

fn token_matches(expected: &str, provided: &str) -> bool {
    if expected.trim().is_empty() || expected.len() != provided.len() {
        return false;
    }
    expected
        .as_bytes()
        .iter()
        .zip(provided.as_bytes())
        .fold(0u8, |acc, (a, b)| acc | (a ^ b))
        == 0
}

pub async fn run(listen: &str, token: Option<String>, show_token: bool) -> Result<()> {
    let run_dir = texo_proto::paths::run_dir();
    let (token, token_path) = resolve_token(&run_dir, token)?;

    let addr: SocketAddr = listen
        .parse()
        .with_context(|| format!("Invalid address: {listen}"))?;
    let listener = TcpListener::bind(addr)
        .await
        .with_context(|| format!("Failed to bind to {addr}"))?;
    let bound_addr = listener.local_addr().unwrap_or(addr);

    for line in startup_lines(
        bound_addr,
        &token,
        token_path.as_deref(),
        &machines(&run_dir),
        show_token,
    ) {
        println!("{line}");
    }

    let state = Arc::new(Serve {
        token,
        run_dir: run_dir.clone(),
        uploads: Arc::new(crate::agent_input_upload::Uploads::new()),
    });
    crate::layout_sync::spawn_periodic_sync();

    loop {
        let (stream, _) = listener.accept().await?;
        let state = state.clone();
        tokio::spawn(async move {
            if let Err(e) = serve_one(stream, state).await {
                tracing::debug!("Connection closed: {e:#}");
            }
        });
    }
}

#[cfg(unix)]
enum ExistingTokenFile {
    Missing,
    Trusted,
    NeedsRotation,
}

#[cfg(unix)]
fn check_owner(label: &str, path: &Path, actual_uid: u32, expected_uid: u32) -> Result<()> {
    anyhow::ensure!(
        actual_uid == expected_uid,
        "Refusing {label} owned by UID {actual_uid} (expected {expected_uid}): {}",
        path.display()
    );
    Ok(())
}

#[cfg(unix)]
fn check_token_owner(path: &Path, actual_uid: u32, expected_uid: u32) -> Result<()> {
    check_owner("serve-token", path, actual_uid, expected_uid)
}

#[cfg(unix)]
fn check_run_dir_owner(path: &Path, actual_uid: u32, expected_uid: u32) -> Result<()> {
    check_owner("run directory", path, actual_uid, expected_uid)
}

#[cfg(unix)]
fn strip_trailing_slashes(path: &Path) -> PathBuf {
    use std::os::unix::ffi::{OsStrExt, OsStringExt};

    let bytes = path.as_os_str().as_bytes();
    let mut end = bytes.len();
    while end > 1 && bytes[end - 1] == b'/' {
        end -= 1;
    }
    PathBuf::from(std::ffi::OsString::from_vec(bytes[..end].to_vec()))
}

#[cfg(unix)]
fn inspect_existing_token_file(
    dir_fd: &rustix::fd::OwnedFd,
    path: &Path,
) -> Result<ExistingTokenFile> {
    use rustix::fs::{AtFlags, FileType};

    let stat = match rustix::fs::statat(dir_fd, "serve-token", AtFlags::SYMLINK_NOFOLLOW) {
        Ok(stat) => stat,
        Err(rustix::io::Errno::NOENT) => {
            return Ok(ExistingTokenFile::Missing);
        }
        Err(err) => {
            return Err(err)
                .with_context(|| format!("Failed to inspect serve-token at {}", path.display()));
        }
    };
    let file_type = FileType::from_raw_mode(stat.st_mode);
    if file_type == FileType::Symlink {
        bail!("Refusing symlink serve-token at {}", path.display());
    }
    if file_type != FileType::RegularFile {
        bail!("Refusing non-regular serve-token at {}", path.display());
    }
    let expected_uid = rustix::process::getuid().as_raw();
    check_token_owner(path, stat.st_uid, expected_uid)?;
    if (u32::from(stat.st_mode) & 0o077) != 0 {
        return Ok(ExistingTokenFile::NeedsRotation);
    }
    Ok(ExistingTokenFile::Trusted)
}

#[cfg(unix)]
fn read_trusted_token(dir_fd: &rustix::fd::OwnedFd, path: &Path) -> Result<Option<String>> {
    use rustix::fs::{FileType, Mode, OFlags};
    use std::io::Read;

    let fd = match rustix::fs::openat(
        dir_fd,
        "serve-token",
        OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK,
        Mode::empty(),
    ) {
        Ok(fd) => fd,
        Err(rustix::io::Errno::NOENT) => return Ok(None),
        Err(err) => {
            return Err(err)
                .with_context(|| format!("Failed to open serve-token at {}", path.display()));
        }
    };
    let mut file = std::fs::File::from(fd);
    let stat = rustix::fs::fstat(&file)
        .with_context(|| format!("Failed to stat opened serve-token at {}", path.display()))?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile {
        bail!("Refusing non-regular serve-token at {}", path.display());
    }
    let expected_uid = rustix::process::getuid().as_raw();
    check_token_owner(path, stat.st_uid, expected_uid)?;
    if (u32::from(stat.st_mode) & 0o077) != 0 {
        return Ok(None);
    }
    let mut existing = String::new();
    file.read_to_string(&mut existing)
        .with_context(|| format!("Failed to read serve-token at {}", path.display()))?;
    Ok(validate_token(existing.trim()).ok())
}

#[cfg(unix)]
fn ensure_token_dir(run_dir: &Path) -> Result<rustix::fd::OwnedFd> {
    use rustix::fs::{FileType, Mode, OFlags};
    use std::os::unix::fs::{DirBuilderExt, MetadataExt};

    let normalized = strip_trailing_slashes(run_dir);
    let expected_uid = rustix::process::getuid().as_raw();

    match std::fs::symlink_metadata(&normalized) {
        Ok(meta) => {
            let file_type = meta.file_type();
            if file_type.is_symlink() {
                bail!("Refusing symlink run directory at {}", run_dir.display());
            }
            if !file_type.is_dir() {
                bail!("Refusing non-directory run path at {}", run_dir.display());
            }
            check_run_dir_owner(run_dir, meta.uid(), expected_uid)?;
        }
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            std::fs::DirBuilder::new()
                .recursive(true)
                .mode(0o700)
                .create(&normalized)
                .with_context(|| format!("Failed to create run directory {}", run_dir.display()))?;
        }
        Err(err) => {
            return Err(err).with_context(|| {
                format!("Failed to inspect run directory {}", run_dir.display())
            });
        }
    }

    let dir_fd = rustix::fs::open(
        &normalized,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )
    .with_context(|| format!("Failed to open run directory {}", run_dir.display()))?;

    let stat = rustix::fs::fstat(&dir_fd)
        .with_context(|| format!("Failed to stat run directory {}", run_dir.display()))?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::Directory {
        bail!("Refusing non-directory run path at {}", run_dir.display());
    }
    check_run_dir_owner(run_dir, stat.st_uid, expected_uid)?;

    if (u32::from(stat.st_mode) & 0o077) != 0 {
        rustix::fs::fchmod(&dir_fd, Mode::RWXU).with_context(|| {
            format!(
                "Failed to set 0700 permissions on run directory {}",
                run_dir.display()
            )
        })?;
        let verified = rustix::fs::fstat(&dir_fd).with_context(|| {
            format!(
                "Failed to verify permissions on run directory {}",
                run_dir.display()
            )
        })?;
        check_run_dir_owner(run_dir, verified.st_uid, expected_uid)?;
        if (u32::from(verified.st_mode) & 0o077) != 0 {
            bail!(
                "Refusing overly permissive run directory {} (mode {:04o})",
                run_dir.display(),
                u32::from(verified.st_mode) & 0o777
            );
        }
    }

    Ok(dir_fd)
}

#[cfg(unix)]
fn acquire_token_lock(dir_fd: &rustix::fd::OwnedFd, run_dir: &Path) -> Result<std::fs::File> {
    use rustix::fs::{FileType, FlockOperation, Mode, OFlags};

    let lock_path = run_dir.join("serve-token.lock");
    let expected_uid = rustix::process::getuid().as_raw();

    let fd = {
        let mut attempts = 0;
        loop {
            attempts += 1;
            match rustix::fs::openat(
                dir_fd,
                "serve-token.lock",
                OFlags::CREATE | OFlags::RDWR | OFlags::NOFOLLOW | OFlags::CLOEXEC | OFlags::NONBLOCK,
                Mode::RUSR | Mode::WUSR,
            ) {
                Ok(fd) => break fd,
                // Concurrent `openat(O_CREAT)` on macOS/APFS can transiently return ENOENT
                // when racing another creator on the same filename.
                Err(rustix::io::Errno::NOENT) if attempts < 16 => continue,
                Err(err) => {
                    return Err(err).with_context(|| {
                        format!(
                            "Failed to open serve-token lock file {}",
                            lock_path.display()
                        )
                    });
                }
            }
        }
    };
    let file = std::fs::File::from(fd);

    let stat = rustix::fs::fstat(&file).with_context(|| {
        format!(
            "Failed to stat serve-token lock file {}",
            lock_path.display()
        )
    })?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::RegularFile {
        bail!(
            "Refusing non-regular serve-token lock file at {}",
            lock_path.display()
        );
    }
    check_owner("serve-token lock file", &lock_path, stat.st_uid, expected_uid)?;

    if (u32::from(stat.st_mode) & 0o077) != 0 {
        rustix::fs::fchmod(&file, Mode::RUSR | Mode::WUSR).with_context(|| {
            format!(
                "Failed to set 0600 permissions on serve-token lock file {}",
                lock_path.display()
            )
        })?;
        let verified = rustix::fs::fstat(&file).with_context(|| {
            format!(
                "Failed to verify permissions on serve-token lock file {}",
                lock_path.display()
            )
        })?;
        check_owner(
            "serve-token lock file",
            &lock_path,
            verified.st_uid,
            expected_uid,
        )?;
        if (u32::from(verified.st_mode) & 0o077) != 0 {
            bail!(
                "Refusing overly permissive serve-token lock file {} (mode {:04o})",
                lock_path.display(),
                u32::from(verified.st_mode) & 0o777
            );
        }
    }

    loop {
        match rustix::fs::flock(&file, FlockOperation::LockExclusive) {
            Ok(()) => break,
            Err(rustix::io::Errno::INTR) => continue,
            Err(err) => {
                return Err(err).with_context(|| {
                    format!(
                        "Failed to acquire exclusive lock on {}",
                        lock_path.display()
                    )
                });
            }
        }
    }

    Ok(file)
}

#[cfg(not(unix))]
fn ensure_token_dir(run_dir: &Path) -> Result<()> {
    std::fs::create_dir_all(run_dir)
        .with_context(|| format!("Failed to create run directory {}", run_dir.display()))?;
    Ok(())
}

fn random_alnum(len: usize) -> String {
    use rand::Rng;
    let mut rng = rand::rng();
    (0..len)
        .map(|_| {
            let i: usize = rng.random_range(0..36);
            char::from_digit(i as u32, 36).unwrap()
        })
        .collect()
}

#[cfg(unix)]
fn write_token_atomic(
    dir_fd: &rustix::fd::OwnedFd,
    run_dir: &Path,
    path: &Path,
    token: &str,
) -> Result<()> {
    use rustix::fs::{AtFlags, Mode, OFlags};
    use std::io::Write;

    let (tmp_name, tmp_path, mut file) = {
        let mut attempts = 0;
        loop {
            attempts += 1;
            let name = format!(".serve-token.tmp.{}", random_alnum(16));
            let candidate = run_dir.join(&name);
            match rustix::fs::openat(
                dir_fd,
                &name,
                OFlags::WRONLY | OFlags::CREATE | OFlags::EXCL | OFlags::NOFOLLOW | OFlags::CLOEXEC,
                Mode::RUSR | Mode::WUSR,
            ) {
                Ok(fd) => break (name, candidate, std::fs::File::from(fd)),
                Err(rustix::io::Errno::EXIST) if attempts < 16 => continue,
                Err(err) => {
                    return Err(err).with_context(|| {
                        format!(
                            "Failed to create temporary serve-token file {}",
                            candidate.display()
                        )
                    });
                }
            }
        }
    };

    let commit = (|| -> Result<()> {
        rustix::fs::fchmod(&file, Mode::RUSR | Mode::WUSR).with_context(|| {
            format!(
                "Failed to set 0600 permissions on temporary serve-token {}",
                tmp_path.display()
            )
        })?;
        file.write_all(token.as_bytes()).with_context(|| {
            format!(
                "Failed to write temporary serve-token {}",
                tmp_path.display()
            )
        })?;
        file.sync_all().with_context(|| {
            format!(
                "Failed to sync temporary serve-token {}",
                tmp_path.display()
            )
        })?;
        drop(file);
        rustix::fs::renameat(dir_fd, &tmp_name, dir_fd, "serve-token").with_context(|| {
            format!(
                "Failed to replace serve-token {} from {}",
                path.display(),
                tmp_path.display()
            )
        })?;
        Ok(())
    })();

    if commit.is_err() {
        let _ = rustix::fs::unlinkat(dir_fd, &tmp_name, AtFlags::empty());
    }
    commit
}

#[cfg(not(unix))]
fn write_token_atomic(run_dir: &Path, path: &Path, token: &str) -> Result<()> {
    use std::io::Write;

    ensure_token_dir(run_dir)?;

    let (tmp_path, mut file) = {
        let mut attempts = 0;
        loop {
            attempts += 1;
            let candidate = run_dir.join(format!(".serve-token.tmp.{}", random_alnum(16)));
            match std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&candidate)
            {
                Ok(file) => break (candidate, file),
                Err(err) if err.kind() == std::io::ErrorKind::AlreadyExists && attempts < 16 => {
                    continue;
                }
                Err(err) => {
                    return Err(err).with_context(|| {
                        format!(
                            "Failed to create temporary serve-token file {}",
                            candidate.display()
                        )
                    });
                }
            }
        }
    };

    let commit = (|| -> Result<()> {
        file.write_all(token.as_bytes()).with_context(|| {
            format!(
                "Failed to write temporary serve-token {}",
                tmp_path.display()
            )
        })?;
        file.sync_all().with_context(|| {
            format!(
                "Failed to sync temporary serve-token {}",
                tmp_path.display()
            )
        })?;
        drop(file);
        std::fs::rename(&tmp_path, path).with_context(|| {
            format!(
                "Failed to replace serve-token {} from {}",
                path.display(),
                tmp_path.display()
            )
        })?;
        Ok(())
    })();

    if commit.is_err() {
        let _ = std::fs::remove_file(&tmp_path);
    }
    commit
}

///
fn load_or_make_token(run_dir: &Path) -> Result<String> {
    let path = run_dir.join("serve-token");
    #[cfg(unix)]
    {
        let dir_fd = ensure_token_dir(run_dir)?;
        let _lock = acquire_token_lock(&dir_fd, run_dir)?;
        if matches!(
            inspect_existing_token_file(&dir_fd, &path)?,
            ExistingTokenFile::Trusted
        ) {
            if let Some(token) = read_trusted_token(&dir_fd, &path)? {
                return Ok(token);
            }
        }
        let token = random_alnum(32);
        write_token_atomic(&dir_fd, run_dir, &path, &token)?;
        Ok(token)
    }
    #[cfg(not(unix))]
    {
        if let Ok(existing) = std::fs::read_to_string(&path) {
            if let Ok(t) = validate_token(existing.trim()) {
                return Ok(t);
            }
        }
        let token = random_alnum(32);
        write_token_atomic(run_dir, &path, &token)?;
        Ok(token)
    }
}

///
pub(crate) fn machines(run_dir: &Path) -> Vec<String> {
    let mut out = Vec::new();
    if run_dir.join("broker.sock").exists() {
        out.push("local".to_string());
    }
    if let Ok(entries) = std::fs::read_dir(run_dir) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if let Some(rest) = name.strip_prefix("r-") {
                if let Some(short) = rest.strip_suffix(".sock") {
                    out.push(short.to_string());
                }
            }
        }
    }
    out.sort();
    out
}

pub(crate) fn socket_for(run_dir: &Path, machine: &str) -> Result<PathBuf> {
    if machine == "local" {
        return Ok(run_dir.join("broker.sock"));
    }
    if machine.is_empty()
        || !machine
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        bail!("Invalid machine name: {machine}");
    }
    Ok(run_dir.join(format!("r-{machine}.sock")))
}

async fn serve_one(mut stream: TcpStream, state: Arc<Serve>) -> Result<()> {
    let (head, body_start) = read_head(&mut stream).await?;
    let mut lines = head.lines();
    let request_line = lines.next().unwrap_or_default().to_string();
    let mut parts = request_line.split_whitespace();
    let method = parts.next().unwrap_or_default().to_string();
    let target = parts.next().unwrap_or_default().to_string();

    let (path, query) = match target.split_once('?') {
        Some((p, q)) => (p.to_string(), q.to_string()),
        None => (target.clone(), String::new()),
    };

    let ok = query
        .split('&')
        .any(|kv| kv.strip_prefix("t=").is_some_and(|v| token_matches(&state.token, v)))
        || header(&head, "X-Texo-Token")
            .is_some_and(|v| token_matches(&state.token, v));
    if !ok {
        return respond(&mut stream, 401, "text/plain; charset=utf-8", "Invalid token".as_bytes()).await;
    }

    match (method.as_str(), path.as_str()) {
        ("GET", "/") => respond(&mut stream, 200, "text/html; charset=utf-8", PAGE.as_bytes()).await,
        //
        //
        ("GET", "/v") => {
            let body = version_body(&state.run_dir).await?;
            respond(&mut stream, 200, "application/json", &body).await
        }
        ("GET", "/ping") => respond(&mut stream, 200, "application/json", &ping_body()).await,
        //
        //
        //
        //
        ("GET", "/view") => {
            let options = ViewOptions::from_query(&query);
            match query_value(&query, "machine") {
                Some(machine) => {
                    let (status, body) = machine_view_body(&state.run_dir, &machine, options).await;
                    respond(&mut stream, status, "application/json", &body).await
                }
                None => {
                    let body = view_body(&state.run_dir, options).await?;
                    respond(&mut stream, 200, "application/json", &body).await
                }
            }
        }
        ("GET", "/layout") => {
            let body = layout_body()?;
            respond(&mut stream, 200, "application/json", &body).await
        }
        ("GET", "/layout/live") => {
            match live_layout_body().await {
                Ok(body) => respond(&mut stream, 200, "application/json", &body).await,
                Err(error) => respond(&mut stream, 503, "application/json", &serde_json::to_vec(&serde_json::json!({"res":"error", "message":format!("{error:#}")}))?).await,
            }
        }
        ("GET", "/m") => {
            let body = serde_json::to_vec(&machines(&state.run_dir))?;
            respond(&mut stream, 200, "application/json", &body).await
        }
        //
        ("GET", p) if p.starts_with("/f/") => {
            let key = &p["/f/".len()..];
            if !favicon_key_ok(key) {
                return respond(&mut stream, 400, "text/plain; charset=utf-8", "Invalid key".as_bytes())
                    .await;
            }
            match favicon_bytes(key) {
                Ok(bytes) => respond_cached(&mut stream, 200, "image/png", &bytes).await,
                Err(_) => {
                    respond(&mut stream, 404, "text/plain; charset=utf-8", "Image not found".as_bytes())
                        .await
                }
            }
        }
        ("GET", p) if p.starts_with("/e/") => {
            let socket = match socket_for(&state.run_dir, &p[3..]) {
                Ok(s) => s,
                Err(e) => {
                    return respond(&mut stream, 400, "text/plain; charset=utf-8",
                                   e.to_string().as_bytes()).await;
                }
            };
            stream_events(stream, &socket).await
        }
        //
        ("GET",p) if p.starts_with("/runtime/v1/read/")=>{let(status,body)=runtime_read_body(&state.run_dir,&format!("{}?{}",&p["/runtime/v1/read/".len()..],query)).await;respond(&mut stream,status,"application/json",&body).await}
        ("GET", "/runtime/v1/agent-input/capabilities") => respond(&mut stream,200,"application/json",&serde_json::to_vec(&state.uploads.runtime_capabilities())?).await,
        ("POST", "/runtime/v1/agent-input") => {
            let len=header(&head,"Content-Length").and_then(|v|v.parse().ok()).unwrap_or(0);
            let body=read_body(&mut stream,body_start,len).await?;
            let (status,body)=state.uploads.handle_runtime(&state.run_dir,std::str::from_utf8(&body).unwrap_or("")).await;
            respond(&mut stream,status,"application/json",&body).await
        }
        ("GET", p) if p.starts_with("/runtime/v1/agent/") => {
            let rest=format!("{}?{}",&p["/runtime/v1/agent/".len()..],query);
            match attach_runtime(&state.run_dir,&rest,None,"agent_stream").await {
                Ok(upstream)=>stream_agent_events(stream,upstream).await,
                Err(error)=>respond(&mut stream,409,"application/json",&agent_input_error_body(&error)).await,
            }
        }
        ("POST", p) if p.starts_with("/runtime/v1/write/") => {
            let len=header(&head,"Content-Length").and_then(|v|v.parse().ok()).unwrap_or(0);
            let body=read_body(&mut stream,body_start,len).await?;
            let rest=format!("{}?{}",&p["/runtime/v1/write/".len()..],query);
            let (status,body)=runtime_input_body(&state.run_dir,&rest,body).await;
            respond(&mut stream,status,"application/json",&body).await
        }
        ("GET", p) if p.starts_with("/a/") => {
            match attach_to(&state.run_dir, &format!("{}?{}", &p[3..], query)).await {
                Ok(upstream) => stream_agent_events(stream, upstream).await,
                Err(e) => {
                    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\
                                Cache-Control: no-cache\r\nConnection: close\r\n\r\n";
                    stream.write_all(head.as_bytes()).await?;
                    let msg = serde_json::json!({"event": "unreachable", "message": format!("{e:#}")});
                    stream.write_all(format!("data: {msg}\n\n").as_bytes()).await?;
                    stream.flush().await?;
                    Ok(())
                }
            }
        }
        ("POST", p) if p.starts_with("/w/") => {
            let len: usize = header(&head, "Content-Length").and_then(|v| v.parse().ok()).unwrap_or(0);
            let body = read_body(&mut stream, body_start, len).await?;
            if body.is_empty() {
                return respond(&mut stream, 400, "text/plain; charset=utf-8",
                               "body must not be empty".as_bytes()).await;
            }
            match write_agent_input(&state.run_dir, &p[3..], body).await {
                Ok(()) => respond(&mut stream, 200, "application/json", b"{\"res\":\"ok\"}").await,
                Err(e) => {
                    let body = agent_input_error_body(&e);
                    respond(&mut stream, 503, "application/json", &body).await
                }
            }
        }
        ("GET", "/schedules" | "/schedules/timer") => {
            let (status, out) = crate::schedule::api::read(path == "/schedules/timer").await;
            respond(&mut stream, status, "application/json", &out).await
        }
        ("POST", "/schedules") => {
            let len = header(&head, "Content-Length").and_then(|v| v.parse().ok()).unwrap_or(0);
            let body = read_body(&mut stream, body_start, len).await?;
            let (status, out) = crate::schedule::api::write(&body).await;
            respond(&mut stream, status, "application/json", &out).await
        }
        ("POST", "/settings/transaction") => {
            let len: usize = header(&head, "Content-Length").and_then(|v| v.parse().ok()).unwrap_or(0);
            let body = read_body(&mut stream, body_start, len).await?;
            let (status, out) = settings_transaction_body(&body);
            respond(&mut stream, status, "application/json", &out).await
        }
        ("GET", "/settings") => {
            let (status, out) = settings_read_body();
            respond(&mut stream, status, "application/json", &out).await
        }
        ("POST", "/settings") => {
            let len: usize = header(&head, "Content-Length").and_then(|v| v.parse().ok()).unwrap_or(0);
            let body = read_body(&mut stream, body_start, len).await?;
            let (status, out) = settings_patch_body(&body);
            respond(&mut stream, status, "application/json", &out).await
        }
        ("GET", "/fs") => {
            let path = query_value(&query, "path").unwrap_or_default();
            let (status, out) = fs_list_body(&path);
            respond(&mut stream, status, "application/json", &out).await
        }
        ("GET", "/fsread") => {
            let path = query_value(&query, "path").unwrap_or_default();
            let (status, out) = fs_read_body(&path);
            respond(&mut stream, status, "application/json", &out).await
        }
        ("GET", "/fsbytes") => {
            let (status, out) = fs_bytes_query(&query);
            let kind = if status == 200 { "application/octet-stream" } else { "application/json" };
            respond(&mut stream, status, kind, &out).await
        }
        ("POST", "/archives") => {
            let len=header(&head,"Content-Length").and_then(|v|v.parse().ok()).unwrap_or(0);
            let body=read_body(&mut stream,body_start,len).await?;
            let (status,out)=crate::archive_api::call(&state.run_dir,&body).await;
            respond(&mut stream,status,"application/json",&out).await
        }
        ("POST", "/agent-resources/probe") => {
            let len: usize = header(&head, "Content-Length").and_then(|v| v.parse().ok()).unwrap_or(0);
            let body = read_body(&mut stream, body_start, len).await?;
            let (status, out) = crate::agent_router::probe_body(&body).await;
            respond(&mut stream, status, "application/json", &out).await
        }
        ("POST", "/browser/command") => {
            let len: usize = header(&head, "Content-Length").and_then(|v| v.parse().ok()).unwrap_or(0);
            let body = read_body(&mut stream, body_start, len).await?;
            let (status, out) = crate::browser::remote_body(&body).await;
            respond(&mut stream, status, "application/json", &out).await
        }
        ("POST", "/layout/transaction") => {
            let len = header(&head,"Content-Length").and_then(|v|v.parse().ok()).unwrap_or(0);
            let body=read_body(&mut stream,body_start,len).await?;
            let (status,out)=layout_transaction_body(&body).await;
            respond(&mut stream,status,"application/json",&out).await
        }
        ("POST", "/layout/op") => {
            let len: usize = header(&head, "Content-Length").and_then(|v| v.parse().ok()).unwrap_or(0);
            let body = read_body(&mut stream, body_start, len).await?;
            let (status, out) = layout_op_body(&body);
            respond(&mut stream, status, "application/json", &out).await
        }
        ("POST", p) if p.starts_with("/r/") => {
            let socket = match socket_for(&state.run_dir, &p[3..]) {
                Ok(s) => s,
                Err(e) => {
                    return respond(&mut stream, 400, "text/plain; charset=utf-8",
                                   e.to_string().as_bytes()).await;
                }
            };
            let len: usize = header(&head, "Content-Length").and_then(|v| v.parse().ok()).unwrap_or(0);
            let body = read_body(&mut stream, body_start, len).await?;
            match ask(&socket, &body).await {
                Ok(reply) => respond(&mut stream, 200, "application/json", reply.as_bytes()).await,
                Err(e) => {
                    let body = serde_json::to_vec(&serde_json::json!({
                        "res": "error", "message": format!("{e:#}")
                    }))?;
                    respond(&mut stream, 503, "application/json", &body).await
                }
            }
        }
        _ => respond(&mut stream, 404, "text/plain; charset=utf-8", "Not found".as_bytes()).await,
    }
}

///
pub(crate) async fn version_body(run_dir: &Path) -> Result<Vec<u8>> {
    let names = machines(run_dir);
    let infos = join_all(names.iter().map(|name| async move {
        let sock = socket_for(run_dir, name).ok()?;
        tokio::time::timeout(HELLO_TIMEOUT, hello(&sock)).await.ok()?.ok()
    }))
    .await;
    let mut found = serde_json::Map::new();
    for (name, info) in names.into_iter().zip(infos) {
        found.insert(name, info.unwrap_or(serde_json::Value::Null));
    }
    Ok(serde_json::to_vec(&serde_json::json!({
        "serve": texo_proto::BUILD_SHA,
        "serve_features": SERVE_FEATURES,
        "machines": found,
    }))?)
}

///
pub(crate) fn ping_body() -> Vec<u8> {
    serde_json::to_vec(&serde_json::json!({ "serve": texo_proto::BUILD_SHA })).unwrap_or_default()
}

///
///
pub(crate) async fn view_body(run_dir: &Path, options: ViewOptions) -> Result<Vec<u8>> {
    let names = machines(run_dir);
    let lists = join_all(names.iter().map(|name| bound_sessions(run_dir, name, options.archived))).await;
    let mut all = Vec::new();
    for (name, result) in names.into_iter().zip(lists) {
        if let Some((mut sessions, source)) = result {
            if !options.archived {
                sessions.retain(|s| !s.archived);
            }
            all.push(crate::serve_view::MachineList { machine: name, sessions, source });
        }
    }
    let view = crate::serve_view::build(all)?;
    Ok(texo_layout::session_rows::to_vec_within(view, VIEW_BUDGET)?)
}

/// Interactive changes only need the machine that acknowledged the mutation.
/// A disconnected, unrelated remote must not hold up a local tab operation.
pub(crate) async fn machine_view_body(run_dir: &Path, machine: &str, options: ViewOptions) -> (u16, Vec<u8>) {
    if socket_for(run_dir, machine).is_err() || !machines(run_dir).iter().any(|name| name == machine) {
        return (400, crate::serve_stdio::error_json_msg("Unknown execution machine"));
    }
    let Some((mut sessions,source)) = bound_sessions(run_dir, machine, options.archived).await else {
        return (503, crate::serve_stdio::error_json_msg("Execution machine is temporarily unreachable"));
    };
    if !options.archived {
        sessions.retain(|s| !s.archived);
    }
    let list = crate::serve_view::MachineList { machine: machine.to_owned(), sessions, source };
    match crate::serve_view::build(vec![list])
        .and_then(|view| Ok(texo_layout::session_rows::to_vec_within(view, VIEW_BUDGET)?)) {
        Ok(body) => (200, body),
        Err(error) => (500, crate::serve_stdio::error_json_msg(&format!("{error:#}"))),
    }
}

///
///
async fn bound_sessions(run_dir:&Path,name:&str,include_archived:bool)->Option<(Vec<texo_proto::model::Session>,Option<texo_proto::broker::RuntimeSource>)> {
    let sock=socket_for(run_dir,name).ok()?;
    let request:&[u8]=if include_archived {b"{\"seq\":1,\"req\":\"runtime_catalog\"}"} else {b"{\"seq\":1,\"req\":\"runtime_catalog\",\"include_archived\":false}"};
    let reply=tokio::time::timeout(LIST_TIMEOUT,ask(&sock,request)).await.ok()?.ok()?;
    if let Ok(texo_proto::broker::Envelope{body:texo_proto::broker::Response::RuntimeCatalog{source,sessions},..})=serde_json::from_str(&reply) {
        return Some((sessions,Some(source)));
    }
    // Read-only compatibility. Rows remain unproven for new runtime admission.
    Some((list_sessions(run_dir,name,include_archived).await?,None))
}

async fn list_sessions(run_dir: &Path, name: &str, include_archived: bool) -> Option<Vec<texo_proto::model::Session>> {
    let sock = socket_for(run_dir, name).ok()?;
    let line: &[u8] = if include_archived {
        b"{\"seq\":1,\"req\":\"list_sessions\"}"
    } else {
        b"{\"seq\":1,\"req\":\"list_sessions\",\"include_archived\":false}"
    };
    let request = ask(&sock, line);
    let reply = tokio::time::timeout(LIST_TIMEOUT, request).await.ok()?.ok()?;
    let mut v: serde_json::Value = serde_json::from_str(&reply).ok()?;
    serde_json::from_value(v.get_mut("sessions")?.take()).ok()
}

///
pub(crate) fn settings_transaction_body(body: &[u8]) -> (u16, Vec<u8>) {
    let value = serde_json::from_slice(body).map_err(anyhow::Error::from)
        .and_then(|command| crate::settings_transactions::transaction(&crate::settings_ops::path(), &command));
    match value {
        Ok(v) => (200, serde_json::to_vec(&v).unwrap_or_default()),
        Err(_) => (409, crate::serve_stdio::error_json_msg("Settings transaction is unconfirmed; keep querying the original request instead of resending it")),
    }
}

pub(crate) fn settings_read_body() -> (u16, Vec<u8>) {
    match crate::settings_ops::read() {
        Ok(v) => (200, serde_json::to_vec(&v).unwrap_or_default()),
        Err(e) => (500, crate::serve_stdio::error_json_msg(&format!("{e:#}"))),
    }
}

pub(crate) fn settings_patch_body(body: &[u8]) -> (u16, Vec<u8>) {
    let patch: serde_json::Value = match serde_json::from_slice(body) {
        Ok(v) => v,
        Err(e) => return (400, crate::serve_stdio::error_json_msg(&format!("Invalid patch: {e}"))),
    };
    match crate::settings_ops::patch(&patch) {
        Ok(v) => (200, serde_json::to_vec(&v).unwrap_or_default()),
        Err(e) => (409, crate::serve_stdio::error_json_msg(&format!("{e:#}"))),
    }
}

///
pub(crate) fn fs_list_body(path: &str) -> (u16, Vec<u8>) {
    match crate::files::list(path) {
        Ok(listing) => (200, serde_json::to_vec(&listing).unwrap_or_default()),
        Err(e) => (404, crate::serve_stdio::error_json_msg(&format!("{e}"))),
    }
}

pub(crate) fn fs_read_body(path: &str) -> (u16, Vec<u8>) {
    match crate::files::read(path) {
        Ok((text, truncated, size)) => (
            200,
            serde_json::to_vec(&serde_json::json!({
                "text": text, "truncated": truncated, "size": size,
            }))
            .unwrap_or_default(),
        ),
        Err(e) => (404, crate::serve_stdio::error_json_msg(&format!("{e}"))),
    }
}

pub(crate) fn fs_bytes_body(path: &str) -> (u16, Vec<u8>) {
    match crate::files::read_bytes(path) {
        Ok(bytes) => (200, bytes),
        Err(e) => (404, crate::serve_stdio::error_json_msg(&format!("{e:#}"))),
    }
}

/// Shared by HTTP and stdio, including the legacy whole-file behavior.
pub(crate) fn fs_bytes_query(query: &str) -> (u16, Vec<u8>) {
    let path = query_value(query, "path").unwrap_or_default();
    let Some(offset) = query_value(query, "offset") else { return fs_bytes_body(&path) };
    let Ok(offset) = offset.parse::<u64>() else {
        return (400, crate::serve_stdio::error_json_msg("Invalid file offset"));
    };
    match crate::files::read_bytes_range(&path, offset) {
        Ok(bytes) => (200, bytes),
        Err(e) => (409, crate::serve_stdio::error_json_msg(&format!("{e:#}"))),
    }
}

///
pub(crate) fn layout_op_body(body: &[u8]) -> (u16, Vec<u8>) {
    let op: crate::layout_ops::LayoutOp = match serde_json::from_slice(body) {
        Ok(op) => op,
        Err(e) => return (400, crate::serve_stdio::error_json_msg(&format!("Invalid patch: {e}"))),
    };
    match crate::layout_ops::apply(op) {
        Ok(root) => (
            200,
            serde_json::to_vec(&root).unwrap_or_else(|_| b"{}".to_vec()),
        ),
        Err(e) => (409, serde_json::to_vec(&serde_json::json!({"error":format!("{e:#}"),"outcome":if e.downcast_ref::<crate::layout_ops::Rejected>().is_some() {"rejected"} else {"unknown"}})).unwrap()),
    }
}

/// Durable receipt protocol is distinct from legacy raw Workspaces reads/writes.
pub(crate) async fn layout_transaction_body(body: &[u8]) -> (u16, Vec<u8>) {
    let Ok(request) = serde_json::from_slice::<serde_json::Value>(body) else {
        return (400, b"{\"outcome\":\"rejected\"}".to_vec());
    };
    if request["op"] != "layout_transaction" || !matches!(request["action"].as_str(),Some("capabilities"|"query"|"execute"|"seal")) {
        return (400, b"{\"outcome\":\"rejected\"}".to_vec());
    }
    let action = request["action"].as_str().unwrap_or_default().to_string();
    match tokio::task::spawn_blocking(move || crate::layout_ops::exchange(&request,true)).await {
        Ok(Ok(value)) => {
            if action == "execute" && value["outcome"] == "saved" && crate::layout_ops::uses_core_host() {
                tokio::spawn(async {
                    let _ = crate::layout_sync::sync_once(&texo_proto::paths::root()).await;
                });
            }
            (200,serde_json::to_vec(&value).unwrap())
        }
        _ => (503,b"{\"outcome\":\"unknown\",\"message\":\"Layout host unavailable\"}".to_vec()),
    }
}

pub(crate) fn layout_body() -> Result<Vec<u8>> {
    let root = texo_proto::paths::root();
    match crate::workspaces_store::load(&root) {
        Ok(Some(value)) => Ok(serde_json::to_vec(&value)?),
        Ok(None) => Ok(serde_json::to_vec(&serde_json::json!({
            "list": [], "currentID": serde_json::Value::Null,
        }))?),
        Err(e) => Ok(serde_json::to_vec(&serde_json::json!({
            "list": [], "currentID": serde_json::Value::Null,
            "note": format!("{e}"),
        }))?),
    }
}

/// Explicit live query for actions whose destination must be confirmed. Keep the
/// legacy /layout read separate; a missing account host must never select a stale
/// cached workspace as a fork destination. Do not block the streaming executor.
pub(crate) async fn live_layout_body() -> Result<Vec<u8>> {
    tokio::task::spawn_blocking(|| -> Result<Vec<u8>> {
        Ok(serde_json::to_vec(&crate::layout_ops::query()?)?)
    }).await?
}

pub(crate) fn favicon_bytes(key: &str) -> std::io::Result<Vec<u8>> {
    std::fs::read(texo_proto::paths::root().join("favicons").join(format!("{key}.png")))
}

pub(crate) fn favicon_key_ok(key: &str) -> bool {
    !key.is_empty()
        && key.len() <= 80
        && key
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == '_')
        && !key.contains("..")
}

///
pub(crate) async fn hello(socket: &Path) -> Result<serde_json::Value> {
    let reply = ask(socket, b"{\"seq\":1,\"req\":\"hello\"}").await?;
    let v: serde_json::Value = serde_json::from_str(&reply)?;
    Ok(serde_json::json!({
        "build": v.get("build").cloned().unwrap_or(serde_json::Value::Null),
        "features": v.get("features").cloned()
            .unwrap_or(serde_json::Value::Array(vec![])),
        "texo": v.get("exe").and_then(serde_json::Value::as_str).map(ctx_beside),
    }))
}

///
fn ctx_beside(exe: &str) -> String {
    match exe.rsplit_once('/') {
        Some((dir, _)) => format!("{dir}/texo"),
        None => "texo".into(),
    }
}

///
///
pub(crate) fn query_value(query: &str, key: &str) -> Option<String> {
    let raw = query
        .split('&')
        .find_map(|kv| kv.strip_prefix(&format!("{key}="))) ?;
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' if i + 2 < bytes.len() => {
                let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).ok()?;
                out.push(u8::from_str_radix(hex, 16).ok()?);
                i += 3;
            }
            b'+' => { out.push(b' '); i += 1; }
            c => { out.push(c); i += 1; }
        }
    }
    Some(String::from_utf8_lossy(&out).into_owned())
}

fn header<'a>(head: &'a str, name: &str) -> Option<&'a str> {
    head.lines().find_map(|l| {
        let (k, v) = l.split_once(':')?;
        k.eq_ignore_ascii_case(name).then(|| v.trim())
    })
}

async fn read_head(stream: &mut TcpStream) -> Result<(String, Vec<u8>)> {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 1024];
    loop {
        let n = stream.read(&mut chunk).await?;
        if n == 0 {
            bail!("Peer disconnected before completing the response");
        }
        buf.extend_from_slice(&chunk[..n]);
        if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            let head = String::from_utf8_lossy(&buf[..i]).into_owned();
            return Ok((head, buf[i + 4..].to_vec()));
        }
        if buf.len() > 64 * 1024 {
            bail!("Request headers are too long");
        }
    }
}

async fn read_body(stream: &mut TcpStream, mut have: Vec<u8>, len: usize) -> Result<Vec<u8>> {
    while have.len() < len {
        let mut chunk = [0u8; 4096];
        let n = stream.read(&mut chunk).await?;
        if n == 0 {
            break;
        }
        have.extend_from_slice(&chunk[..n]);
    }
    have.truncate(len);
    Ok(have)
}

///
///
pub(crate) async fn ask(socket: &Path, line: &[u8]) -> Result<String> {
    let stream = UnixStream::connect(socket)
        .await
        .with_context(|| format!("Failed to connect to {}", socket.display()))?;
    let (read, mut write) = stream.into_split();
    write.write_all(line).await?;
    if !line.ends_with(b"\n") {
        write.write_all(b"\n").await?;
    }
    write.flush().await?;

    let mut reader = BufReader::new(read);
    let mut reply = String::new();
    reader.read_line(&mut reply).await?;
    Ok(reply)
}

///
pub(crate) async fn attach_to(run_dir: &Path, rest: &str) -> Result<UnixStream> {
    attach_bound(run_dir,rest,None).await
}
/// A strict entry is named in the route, not just an optional JSON field.
/// Old serve implementations reject the route before any legacy attach.
pub(crate) async fn runtime_read_body(run_dir:&Path,rest:&str)->(u16,Vec<u8>){
    let result=async{let(target,query)=rest.split_once('?').unwrap_or((rest,""));let origin:texo_proto::runtime::Origin=serde_json::from_str(&query_value(query,"source").context("original session source required")?)?;
        anyhow::ensure!(origin.valid()&&target==format!("{}/{}",origin.machine,origin.session),"original session source differs");let socket=socket_for(run_dir,&origin.machine)?;
        let request=serde_json::json!({"req":"read_runtime","origin":origin,"epoch":query_value(query,"epoch"),"before":query_value(query,"before").map(|x|x.parse::<u64>()).transpose()?});
        let raw=ask(&socket,serde_json::to_string(&request)?.as_bytes()).await?;let reply:serde_json::Value=serde_json::from_str(&raw)?;anyhow::ensure!(reply["res"]=="runtime_read","original session query refused");anyhow::Ok(raw.into_bytes())}.await;
    match result{Ok(body)=>(200,body),Err(error)=>(409,agent_input_error_body(&error))}
}
pub(crate) fn require_runtime(rest:&str,provided:Option<&texo_proto::runtime::Attach>,kind:&str)->Result<texo_proto::runtime::Attach>{
    let (target,query)=rest.split_once('?').unwrap_or((rest,""));
    let from_query=query_value(query,"runtime").map(|v|serde_json::from_str::<texo_proto::runtime::Attach>(&v)).transpose()?;
    if let (Some(a),Some(b))=(provided,from_query.as_ref()){anyhow::ensure!(a==b,"conflicting original runtime metadata");}
    let a=provided.or(from_query.as_ref()).context("strict runtime metadata required")?;
    anyhow::ensure!(a.valid()&&a.kind==kind&&target==format!("{}/{}",a.machine,a.session),"original runtime target differs");Ok(a.clone())
}
pub(crate) async fn attach_runtime(run_dir:&Path,rest:&str,provided:Option<&texo_proto::runtime::Attach>,kind:&str)->Result<UnixStream>{
    let a=require_runtime(rest,provided,kind)?;attach_bound(run_dir,rest,Some(&a)).await
}
pub(crate) async fn runtime_input_body(run_dir:&Path,rest:&str,body:Vec<u8>)->(u16,Vec<u8>){
    if body.is_empty(){return(400,br#"{"res":"error","delivery":"not_sent","message":"input required"}"#.to_vec());}
    let result=async{let a=require_runtime(rest,None,"agent_stream")?;write_agent_input_bound(run_dir,rest,body,Some(&a)).await}.await;
    match result{Ok(())=>(200,br#"{"res":"ok"}"#.to_vec()),Err(error)=>(409,agent_input_error_body(&error))}
}
pub(crate) async fn attach_bound(run_dir:&Path,rest:&str,runtime:Option<&texo_proto::runtime::Attach>)->Result<UnixStream>{
    let (rest, query) = rest.split_once('?').unwrap_or((rest, ""));
    let sync = query_value(query, "sync").as_deref() == Some("1");
    let (machine, session) = rest.split_once('/').context("Expected path <machine>/<session>")?;
    if session.is_empty() || !session.chars().all(|c| c.is_ascii_alphanumeric()) {
        bail!("Invalid session ID: {session}");
    }
    let from_query=query_value(query,"runtime").map(|v|serde_json::from_str::<texo_proto::runtime::Attach>(&v)).transpose()?;
    if let (Some(a),Some(b))=(runtime,from_query.as_ref()){anyhow::ensure!(a==b,"conflicting runtime admission metadata");}
    let runtime=runtime.or(from_query.as_ref());
    if let Some(a)=runtime {anyhow::ensure!(a.valid()&&a.machine==machine&&a.session==session,"original runtime target differs");}
    let socket = socket_for(run_dir, machine)?;
    let mut stream = UnixStream::connect(&socket)
        .await
        .with_context(|| format!("Failed to connect to {}", socket.display()))?;

    let line = serde_json::to_string(
        &serde_json::json!({"seq": 1, "req": if runtime.is_some(){"attach_runtime"}else if sync { "attach_agent" } else { "attach_session" }, "session": session,"runtime":runtime,"history":sync,
            "after": query_value(query, "after").and_then(|v| v.parse::<u64>().ok()),
            "epoch": query_value(query, "epoch"),
            "before": query_value(query, "before").and_then(|v| v.parse::<u64>().ok())}),
    )?;
    stream.write_all(line.as_bytes()).await?;
    stream.write_all(b"\n").await?;
    stream.flush().await?;

    let mut reply = Vec::new();
    let mut byte = [0u8; 1];
    loop {
        let n = stream.read(&mut byte).await?;
        if n == 0 {
            bail!("Broker disconnected before completing the response");
        }
        if byte[0] == b'\n' {
            break;
        }
        reply.push(byte[0]);
        if reply.len() > 64 * 1024 {
            bail!("Attach receipt exceeds the size of an NDJSON line");
        }
    }
    let v: serde_json::Value = serde_json::from_slice(&reply).context("Failed to decode attach receipt")?;
    if v.get("res").and_then(|r| r.as_str()) != Some("ok") {
        let msg = v.get("message").and_then(|m| m.as_str()).unwrap_or("Attach rejected");
        bail!("{msg}");
    }
    Ok(stream)
}

///
async fn stream_agent_events(mut stream: TcpStream, upstream: UnixStream) -> Result<()> {
    use texo_proto::attach::HostFrame;

    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\
                Cache-Control: no-cache\r\nConnection: close\r\n\r\n";
    stream.write_all(head.as_bytes()).await?;
    stream.flush().await?;

    let (mut rd, _wr) = upstream.into_split();
    let mut frames = Vec::new();
    let mut lines = Vec::new();
    let mut chunk = vec![0u8; 16 * 1024];
    loop {
        let n = rd.read(&mut chunk).await?;
        if n == 0 {
            stream.write_all(b"data: {\"event\":\"gone\"}\n\n").await?;
            stream.flush().await?;
            return Ok(());
        }
        frames.extend_from_slice(&chunk[..n]);
        while let Some((frame, used)) = HostFrame::decode(&frames)? {
            frames.drain(..used);
            match frame {
                HostFrame::Output(b) | HostFrame::History(b) | HostFrame::Restore(b) => {
                    lines.extend_from_slice(&b);
                    while let Some(i) = lines.iter().position(|&c| c == b'\n') {
                        let line: Vec<u8> = lines.drain(..=i).collect();
                        let text = String::from_utf8_lossy(&line[..line.len() - 1]).into_owned();
                        if text.trim().is_empty() {
                            continue;
                        }
                        stream.write_all(format!("data: {text}\n\n").as_bytes()).await?;
                    }
                    stream.flush().await?;
                }
                HostFrame::Size { .. } | HostFrame::ShellCommandPasted(_) => {}
                HostFrame::Exited { code } => {
                    let msg = format!("data: {{\"event\":\"exited\",\"code\":{code}}}\n\n");
                    stream.write_all(msg.as_bytes()).await?;
                    stream.flush().await?;
                    return Ok(());
                }
            }
        }
    }
}

///
pub(crate) async fn write_agent_input(run_dir: &Path, rest: &str, body: Vec<u8>) -> Result<()> {
    write_agent_input_bound(run_dir,rest,body,None).await
}
async fn write_agent_input_bound(run_dir:&Path,rest:&str,body:Vec<u8>,required:Option<&texo_proto::runtime::Attach>)->Result<()> {
    use texo_proto::attach::ClientFrame;

    let query=rest.split_once('?').map(|(_,q)|q).unwrap_or("");
    let strict=query_value(query,"runtime").map(|value|serde_json::from_str::<texo_proto::runtime::Attach>(&value)).transpose()?;
    if let Some(a)=&strict{anyhow::ensure!(a.kind=="agent_stream","agent input requires original agent stream");}
    if let Some(required)=required{anyhow::ensure!(strict.as_ref()==Some(required),"strict runtime input target differs");}
    let receipt=if strict.is_some(){Some(rand::random::<[u8;16]>())}else{None};
    let mut upstream = attach_bound(run_dir, rest,required).await?;
    let mut line = body;
    if !line.ends_with(b"\n") {
        line.push(b'\n');
    }
    let mut out = Vec::new();
    ClientFrame::Input(line).encode(&mut out);
    if let Some(nonce)=receipt{ClientFrame::ProbeAgentInput{nonce}.encode(&mut out);}
    ClientFrame::Detach.encode(&mut out);
    upstream.write_all(&out).await.map_err(|e| AgentInputUnknown(e.to_string()))?;
    upstream.flush().await.map_err(|e| AgentInputUnknown(e.to_string()))?;

    drain_agent_input_transport(&mut upstream, receipt).await
}

// The host's queue receipt is a small scalar record, not a history envelope.
// Keep this budget independent of the much larger input/history byte budgets.
const MAX_AGENT_INPUT_ACK_RECORD: usize = 4 * 1024;

struct AgentInputTransportAck {
    expected: String,
    record: Vec<u8>,
    discarding: bool,
    confirmed: bool,
}

impl AgentInputTransportAck {
    fn new(nonce: [u8; 16]) -> Self {
        Self {
            expected: nonce.iter().map(|b| format!("{b:02x}")).collect(),
            record: Vec::with_capacity(MAX_AGENT_INPUT_ACK_RECORD),
            discarding: false,
            confirmed: false,
        }
    }

    fn output(&mut self, bytes: &[u8]) {
        if self.confirmed {
            return;
        }
        // Visit each newly received byte once. A large unrelated NDJSON record
        // is discarded only by this receipt observer until its real delimiter;
        // it is never parsed, truncated in the journal, or mistaken for an ACK.
        for part in bytes.split_inclusive(|b| *b == b'\n') {
            if !self.discarding {
                if part.len() > MAX_AGENT_INPUT_ACK_RECORD - self.record.len() {
                    self.record.clear();
                    self.discarding = true;
                } else {
                    self.record.extend_from_slice(part);
                }
            }
            if part.ends_with(b"\n") {
                if !self.discarding {
                    if let Ok(value) = serde_json::from_slice::<serde_json::Value>(&self.record) {
                        self.confirmed = value["type"] == "agent_input_transport"
                            && value["version"] == 1
                            && value["nonce"] == self.expected.as_str()
                            && value["input_barrier"] == true;
                    }
                }
                self.record.clear();
                self.discarding = false;
                if self.confirmed {
                    return;
                }
            }
        }
    }
}

async fn drain_agent_input_transport(
    upstream: &mut (impl tokio::io::AsyncRead + Unpin),
    receipt: Option<[u8; 16]>,
) -> Result<()> {

    let mut sink = vec![0u8; 16 * 1024];
    let mut frames = input_transport::Frames::default();
    let mut receipt = receipt.map(AgentInputTransportAck::new);
    let drained = tokio::time::timeout(std::time::Duration::from_secs(10), async {
        loop {
            let n=upstream.read(&mut sink).await?;
            if n == 0 {
                if !frames.at_boundary() {
                    return Err(std::io::Error::other("original host ended inside an attach frame"));
                }
                return if receipt.as_ref().map_or(true, |ack| ack.confirmed) {
                    Ok::<(), std::io::Error>(())
                } else {
                    Err(std::io::Error::other("original host did not acknowledge input queue"))
                };
            }
            if let Some(ack) = &mut receipt {
                frames.feed(&sink[..n], |data| ack.output(data)).map_err(std::io::Error::other)?;
            }
        }
    })
    .await;
    match drained {
        Ok(Ok(())) => Ok(()),
        Ok(Err(error)) => Err(AgentInputUnknown(error.to_string()).into()),
        Err(_) => Err(AgentInputUnknown("Host did not acknowledge receipt within 10 seconds; check the original session and do not resend".into()).into()),
    }
}

#[derive(Debug)]
struct AgentInputUnknown(String);
impl std::fmt::Display for AgentInputUnknown {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { write!(f, "{}", self.0) }
}
impl std::error::Error for AgentInputUnknown {}

pub(crate) fn agent_input_error_body(error: &anyhow::Error) -> Vec<u8> {
    serde_json::to_vec(&serde_json::json!({
        "res":"error", "message":format!("{error:#}"),
        "delivery":if error.downcast_ref::<AgentInputUnknown>().is_some() { "unknown" } else { "not_sent" }
    })).expect("JSON string encoding")
}

///
async fn stream_events(mut stream: TcpStream, socket: &Path) -> Result<()> {
    let upstream = match UnixStream::connect(socket).await {
        Ok(s) => s,
        Err(e) => {
            let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\
                        Cache-Control: no-cache\r\nConnection: close\r\n\r\n";
            stream.write_all(head.as_bytes()).await?;
            let msg = serde_json::json!({"event": "unreachable", "message": e.to_string()});
            stream
                .write_all(format!("data: {msg}\n\n").as_bytes())
                .await?;
            stream.flush().await?;
            return Ok(());
        }
    };

    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n\
                Cache-Control: no-cache\r\nConnection: close\r\n\r\n";
    stream.write_all(head.as_bytes()).await?;
    stream.flush().await?;

    let (read, mut write) = upstream.into_split();
    write.write_all(b"{\"req\":\"subscribe\"}\n").await?;
    write.flush().await?;

    let mut reader = BufReader::new(read);
    let mut line = String::new();
    loop {
        line.clear();
        let n = reader.read_line(&mut line).await?;
        if n == 0 {
            stream.write_all(b"data: {\"event\":\"gone\"}\n\n").await?;
            stream.flush().await?;
            return Ok(());
        }
        stream
            .write_all(format!("data: {}\n\n", line.trim_end()).as_bytes())
            .await?;
        stream.flush().await?;
    }
}

async fn respond(
    stream: &mut TcpStream,
    status: u16,
    content_type: &str,
    body: &[u8],
) -> Result<()> {
    let head = format!(
        "HTTP/1.1 {status} OK\r\nContent-Type: {content_type}\r\n\
         Content-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body).await?;
    stream.flush().await?;
    Ok(())
}

///
async fn respond_cached(
    stream: &mut TcpStream,
    status: u16,
    content_type: &str,
    body: &[u8],
) -> Result<()> {
    let head = format!(
        "HTTP/1.1 {status} OK\r\nContent-Type: {content_type}\r\n\
         Cache-Control: public, max-age=31536000, immutable\r\n\
         Content-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body).await?;
    stream.flush().await?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn transport_ack(nonce: [u8; 16]) -> Vec<u8> {
        format!("{}\n", serde_json::json!({"type":"agent_input_transport","version":1,
            "nonce":nonce.iter().map(|b|format!("{b:02x}")).collect::<String>(),"input_barrier":true})).into_bytes()
    }

    #[test]
    fn transport_ack_scanner_is_bounded_and_requires_the_original_complete_record() {
        let nonce = [7; 16];
        let expected = transport_ack(nonce);
        let mut ack = AgentInputTransportAck::new(nonce);
        for invalid in [transport_ack([8;16]), b"{\"type\":\"agent_input_transport\"}\n".to_vec(), vec![0xff,b'\n']] {
            ack.output(&invalid);
            assert!(!ack.confirmed);
        }
        // Even an ACK-looking suffix inside a huge unrelated record is not a record.
        let block = [b'x'; 8192];
        for _ in 0..(20 * 1024 * 1024 / block.len()) {
            ack.output(&block);
            assert!(ack.record.len() <= MAX_AGENT_INPUT_ACK_RECORD);
            assert_eq!(ack.record.capacity(), MAX_AGENT_INPUT_ACK_RECORD);
        }
        ack.output(&expected);
        assert!(!ack.confirmed);
        for byte in &expected[..expected.len()-1] { ack.output(&[*byte]); }
        assert!(!ack.confirmed, "an unterminated JSON value is not a complete receipt");
        ack.output(b"\n");
        assert!(ack.confirmed);

        let mut exact = AgentInputTransportAck::new(nonce);
        let mut padded = vec![b' '; MAX_AGENT_INPUT_ACK_RECORD - expected.len()];
        padded.extend_from_slice(&expected);
        exact.output(&padded); assert!(exact.confirmed);
        let mut oversized = AgentInputTransportAck::new(nonce);
        padded.insert(0,b' '); oversized.output(&padded); assert!(!oversized.confirmed);
        oversized.output(&expected); assert!(oversized.confirmed);
        for (key,value) in [("version",serde_json::json!(2)),("input_barrier",serde_json::json!(false))] {
            let mut value_record: serde_json::Value = serde_json::from_slice(&expected).unwrap();
            value_record[key]=value;
            let mut rejected=AgentInputTransportAck::new(nonce);
            rejected.output(format!("{value_record}\n").as_bytes()); assert!(!rejected.confirmed);
        }
    }

    #[tokio::test]
    async fn transport_drain_handles_late_fragmented_ack_without_buffering_large_records() {
        use texo_proto::attach::HostFrame;
        let nonce=[7;16];
        let (mut client,mut host)=tokio::io::duplex(1024);
        let producer=tokio::spawn(async move {
            let output=HostFrame::Output(vec![b'x';texo_proto::attach::MAX_PAYLOAD]).to_bytes();
            for _ in 0..5 { host.write_all(&output).await.unwrap(); }
            host.write_all(&HostFrame::Output(b"\n".to_vec()).to_bytes()).await.unwrap();
            host.write_all(&HostFrame::Output(transport_ack([8;16])).to_bytes()).await.unwrap();
            // Header/payload fragments and an ACK split across Output frames are legal.
            for part in transport_ack(nonce).chunks(7) {
                for bytes in HostFrame::Output(part.to_vec()).to_bytes().chunks(3) {
                    host.write_all(bytes).await.unwrap();
                }
            }
        });
        drain_agent_input_transport(&mut client,Some(nonce)).await.unwrap();
        producer.await.unwrap();
    }

    #[tokio::test]
    async fn transport_drain_streams_an_old_oversized_output_before_the_original_nonce_ack() {
        use texo_proto::attach::HostFrame;
        let nonce=[7;16];let (mut client,mut host)=tokio::io::duplex(1024);
        let producer=tokio::spawn(async move {
            // This is the actual old host shape: one >4 MiB Output, then the
            // private ACK. No test-side full-payload allocation is necessary.
            let length=20*1024*1024;let mut header=vec![0x81];header.extend_from_slice(&(length as u32).to_be_bytes());
            host.write_all(&header).await.unwrap();let block=[b'x';8192];let mut remaining=length-1;
            while remaining>0 {let n=remaining.min(block.len());host.write_all(&block[..n]).await.unwrap();remaining-=n;}
            host.write_all(b"\n").await.unwrap();
            host.write_all(&HostFrame::Output(transport_ack([8;16])).to_bytes()).await.unwrap();
            for part in transport_ack(nonce).chunks(7) {host.write_all(&HostFrame::Output(part.to_vec()).to_bytes()).await.unwrap();}
        });
        drain_agent_input_transport(&mut client,Some(nonce)).await.unwrap();producer.await.unwrap();
    }

    #[tokio::test]
    async fn transport_drain_fails_closed_for_wrong_missing_truncated_or_oversized_receipts() {
        use texo_proto::attach::{HostFrame,MAX_PAYLOAD};
        let nonce=[7;16]; let good=HostFrame::Output(transport_ack(nonce)).to_bytes();
        let mut unterminated=transport_ack(nonce);unterminated.pop();
        let mut truncated_after=good.clone();truncated_after.extend_from_slice(&[0x81,0,0]);
        let mut truncated_payload=good.clone();truncated_payload.extend_from_slice(&[0x81,0,0,0,2,b'x']);
        let mut oversized=vec![0x81];oversized.extend_from_slice(&((input_transport::MAX_DRAIN_PAYLOAD+1) as u32).to_be_bytes());
        let mut large_missing_body=vec![0x81];large_missing_body.extend_from_slice(&((MAX_PAYLOAD+1) as u32).to_be_bytes());
        for bytes in [Vec::new(),HostFrame::Output(transport_ack([8;16])).to_bytes(),
            HostFrame::History(transport_ack(nonce)).to_bytes(),HostFrame::Restore(transport_ack(nonce)).to_bytes(),
            HostFrame::Output(unterminated).to_bytes(),truncated_after,truncated_payload,oversized,large_missing_body,vec![0xff,0,0,0,0]] {
            let error=drain_agent_input_transport(&mut bytes.as_slice(),Some(nonce)).await.unwrap_err();
            let body:serde_json::Value=serde_json::from_slice(&agent_input_error_body(&error)).unwrap();
            assert_eq!(body["delivery"],"unknown");
        }
        drain_agent_input_transport(&mut good.as_slice(),Some(nonce)).await.unwrap();
    }

    #[tokio::test(start_paused=true)]
    async fn transport_drain_keeps_original_ten_second_unknown_timeout() {
        let (mut client,_host)=tokio::io::duplex(1024);
        let start=tokio::time::Instant::now();
        let error=drain_agent_input_transport(&mut client,Some([7;16])).await.unwrap_err();
        assert_eq!(tokio::time::Instant::now()-start,std::time::Duration::from_secs(10));
        assert!(error.to_string().contains("10 seconds"));
        assert!(error.downcast_ref::<AgentInputUnknown>().is_some());
    }

    #[tokio::test]
    async fn agent_input_drains_large_history_before_acknowledging_the_write() {
        use texo_proto::attach::{ClientFrame, HostFrame};
        let dir = tempfile::tempdir_in("/tmp").unwrap();
        let listener = tokio::net::UnixListener::bind(dir.path().join("broker.sock")).unwrap();
        let host = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let mut reader = BufReader::new(socket);
            let mut line = String::new();
            reader.read_line(&mut line).await.unwrap();
            reader.get_mut().write_all(b"{\"res\":\"ok\"}\n").await.unwrap();
            reader.get_mut().write_all(&HostFrame::History(vec![b'x'; 512 * 1024]).to_bytes()).await.unwrap();
            let mut buffered = Vec::new();
            let mut chunk = [0; 4096];
            let mut inputs = Vec::new();
            loop {
                let n = reader.read(&mut chunk).await.unwrap();
                assert!(n > 0, "client must not close while replay is being drained");
                buffered.extend_from_slice(&chunk[..n]);
                while let Some((frame, used)) = ClientFrame::decode(&buffered).unwrap() {
                    buffered.drain(..used);
                    match frame {
                        ClientFrame::Input(data) => inputs.push(data),
                        ClientFrame::Detach => return inputs,
                        _ => {}
                    }
                }
            }
        });
        write_agent_input(dir.path(), "local/a123", br#"{"type":"prompt","text":"second"}"#.to_vec()).await.unwrap();
        assert_eq!(host.await.unwrap(), [b"{\"type\":\"prompt\",\"text\":\"second\"}\n".to_vec()]);
    }

    #[tokio::test]
    async fn agent_input_failure_before_attach_is_not_sent_but_post_write_timeout_is_unknown() {
        let dir = tempfile::tempdir_in("/tmp").unwrap();
        let error = write_agent_input(dir.path(), "local/a123", b"{}".to_vec()).await.unwrap_err();
        let body: serde_json::Value = serde_json::from_slice(&agent_input_error_body(&error)).unwrap();
        assert_eq!(body["delivery"], "not_sent");
        let listener = tokio::net::UnixListener::bind(dir.path().join("broker.sock")).unwrap();
        let host = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let mut reader = BufReader::new(socket);
            let mut line = String::new(); reader.read_line(&mut line).await.unwrap();
            reader.get_mut().write_all(b"{\"res\":\"ok\"}\n").await.unwrap();
            tokio::time::sleep(std::time::Duration::from_secs(12)).await;
        });
        let error = write_agent_input(dir.path(), "local/a123", b"{}".to_vec()).await.unwrap_err();
        let body: serde_json::Value = serde_json::from_slice(&agent_input_error_body(&error)).unwrap();
        assert_eq!(body["delivery"], "unknown");
        host.abort();
    }

    #[tokio::test]
    async fn snapshot_query_reaches_the_broker_and_preserves_initial_frames() {
        let dir = tempfile::tempdir_in("/tmp").unwrap();
        let listener = tokio::net::UnixListener::bind(dir.path().join("broker.sock")).unwrap();
        let upstream = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let mut reader = BufReader::new(socket);
            let mut line = String::new();
            reader.read_line(&mut line).await.unwrap();
            let request: serde_json::Value = serde_json::from_str(&line).unwrap();
            assert_eq!(request["req"], "attach_agent");
            assert_eq!(request["after"], 42);
            assert_eq!(request["epoch"], "a+b");
            assert_eq!(request["before"], 10);
            reader.get_mut().write_all(b"{\"res\":\"ok\"}\nfirst-frame").await.unwrap();
        });
        let mut socket = attach_to(dir.path(), "local/a3f9k2?sync=1&after=42&epoch=a%2Bb&before=10").await.unwrap();
        let mut bytes = Vec::new(); socket.read_to_end(&mut bytes).await.unwrap();
        assert_eq!(bytes, b"first-frame");
        upstream.await.unwrap();
    }

    #[test]
    fn machine_name_from_url_cannot_escape_the_run_dir() {
        let run = PathBuf::from("/tmp/run");
        for bad in ["../../etc/passwd", "a/b", "..", "a.sock", ""] {
            assert!(socket_for(&run, bad).is_err(), "{bad} 该被拒");
        }
        assert_eq!(
            socket_for(&run, "dev").unwrap(),
            PathBuf::from("/tmp/run/r-dev.sock")
        );
        assert_eq!(
            socket_for(&run, "local").unwrap(),
            PathBuf::from("/tmp/run/broker.sock")
        );
    }

    #[test]
    fn the_android_client_only_asks_for_serve_features_this_build_actually_has() {
        let kotlin = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../test-fixtures/ServeFeatures.txt");
        let src = std::fs::read_to_string(&kotlin)
            .unwrap_or_else(|e| panic!("读不到 {}：{e}", kotlin.display()));
        let used: Vec<String> = src
            .lines()
            .filter_map(|l| {
                let rest = l.trim().strip_prefix("const val ")?;
                let (_, value) = rest.split_once('=')?;
                Some(value.trim().trim_matches('"').to_string())
            })
            .collect();
        assert!(!used.is_empty(), "解不出 Android 用到的 serve 能力 —— 文件写法变了？");
        for name in used {
            assert!(
                SERVE_FEATURES.contains(&name.as_str()),
                "Android 要用 `{name}`，而这一版 SERVE_FEATURES 里没有"
            );
        }
    }

    fn fake_broker(path: PathBuf, name: &'static str, delay: Option<Duration>) {
        let listener = tokio::net::UnixListener::bind(&path).unwrap();
        tokio::spawn(async move {
            let mut held = Vec::new();
            loop {
                let (socket, _) = listener.accept().await.unwrap();
                let Some(delay) = delay else {
                    held.push(socket);
                    continue;
                };
                tokio::spawn(async move {
                    let mut reader = BufReader::new(socket);
                    let mut line = String::new();
                    reader.read_line(&mut line).await.unwrap();
                    tokio::time::sleep(delay).await;
                    let req: serde_json::Value = serde_json::from_str(&line).unwrap();
                    let reply = match req["req"].as_str() {
                        Some("hello") => serde_json::json!({
                            "seq": 1, "res": "ok", "build": format!("b-{name}"),
                            "features": ["x"], "exe": "/opt/texo/bin/texo-broker",
                        }),
                        Some("list_sessions") => serde_json::json!({
                            "seq": 1, "res": "ok", "sessions": [{
                                "id": "zq9t7x", "title": "同名", "created_at": 1,
                                "state": "idle", "liveness": "restorable",
                                "kind": "terminal", "command": [], "cwd": "/w",
                            }],
                        }),
                        other => panic!("假 broker 没料到这条请求：{other:?}"),
                    };
                    reader.get_mut().write_all(format!("{reply}\n").as_bytes()).await.unwrap();
                });
            }
        });
    }

    ///
    fn run_dir_with_two_dead_remotes() -> tempfile::TempDir {
        let dir = tempfile::tempdir_in("/tmp").unwrap();
        let run = dir.path();
        fake_broker(run.join("broker.sock"), "local", Some(Duration::ZERO));
        fake_broker(run.join("r-a-slow.sock"), "a-slow", Some(Duration::from_millis(400)));
        fake_broker(run.join("r-b-dead.sock"), "b-dead", None);
        fake_broker(run.join("r-c-dead.sock"), "c-dead", None);
        dir
    }

    #[tokio::test]
    async fn a_silent_remote_cannot_stall_the_version_probe() {
        let dir = run_dir_with_two_dead_remotes();
        let start = std::time::Instant::now();
        let body = version_body(dir.path()).await.unwrap();
        let took = start.elapsed();

        assert!(took >= HELLO_TIMEOUT, "{took:?}");
        assert!(took < HELLO_TIMEOUT + Duration::from_secs(1), "{took:?}");

        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let m = &v["machines"];
        assert_eq!(m["local"]["build"], "b-local");
        assert_eq!(m["a-slow"]["build"], "b-a-slow");
        assert!(m["b-dead"].is_null() && m["c-dead"].is_null(), "{m}");
        assert_eq!(m.as_object().unwrap().len(), 4, "{m}");
    }

    #[tokio::test]
    async fn a_silent_remote_is_skipped_by_the_view_without_reordering_the_rest() {
        let dir = run_dir_with_two_dead_remotes();
        let start = std::time::Instant::now();
        let body = view_body(dir.path(), ViewOptions::default()).await.unwrap();
        let took = start.elapsed();

        assert!(took >= LIST_TIMEOUT, "{took:?}");
        assert!(took < LIST_TIMEOUT + Duration::from_secs(1), "{took:?}");

        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let machines: Vec<&str> = v["rows"]
            .as_array()
            .unwrap()
            .iter()
            .map(|r| r["machine"].as_str().unwrap())
            .collect();
        assert_eq!(machines, ["a-slow", "local"]);
    }

    #[tokio::test]
    async fn a_machine_view_never_waits_for_unrelated_dead_remotes() {
        let dir = run_dir_with_two_dead_remotes();
        let start = std::time::Instant::now();
        let (status, body) = machine_view_body(dir.path(), "local", ViewOptions::default()).await;
        assert_eq!(status, 200);
        assert!(start.elapsed() < Duration::from_millis(500));
        let view: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(view["rows"].as_array().unwrap().len(), 1);
        assert_eq!(view["rows"][0]["machine"], "local");
        assert_eq!(machine_view_body(dir.path(), "../local", ViewOptions::default()).await.0, 400);
        assert_eq!(machine_view_body(dir.path(), "missing", ViewOptions::default()).await.0, 400);
    }

    fn archive_heavy_broker(
        path: PathBuf,
        active: usize,
        archived: usize,
        honours_filter: bool,
        seen: std::sync::Arc<std::sync::Mutex<Vec<serde_json::Value>>>,
    ) {
        let session = |id: String, created: usize, archived: bool| serde_json::json!({
            "id": id, "title": format!("{id} {}", "很长的标题".repeat(40)), "created_at": created,
            "archived": archived, "state": "idle", "liveness": "restorable",
            "kind": "terminal", "command": ["zsh"], "cwd": "/root/work/project",
        });
        let mut all: Vec<serde_json::Value> = (0..archived).map(|i| session(format!("old{i:05}"), i, true)).collect();
        all.extend((0..active).map(|i| session(format!("live{i:02}"), 100_000 + i, false)));
        let all = std::sync::Arc::new(all);
        let listener = tokio::net::UnixListener::bind(&path).unwrap();
        tokio::spawn(async move {
            loop {
                let (socket, _) = listener.accept().await.unwrap();
                let (all, seen) = (all.clone(), seen.clone());
                tokio::spawn(async move {
                    let mut reader = BufReader::new(socket);
                    let mut line = String::new();
                    reader.read_line(&mut line).await.unwrap();
                    let req: serde_json::Value = serde_json::from_str(&line).unwrap();
                    seen.lock().unwrap().push(req.clone());
                    assert_eq!(req["req"], "runtime_catalog", "{req}");
                    let wanted = !honours_filter || req["include_archived"] != false;
                    let sessions: Vec<&serde_json::Value> =
                        all.iter().filter(|s| wanted || s["archived"] != true).collect();
                    let reply = serde_json::json!({
                        "seq": 1, "res": "runtime_catalog",
                        "source": {"protocol": 1, "resource": "r", "root": "root", "incarnation": "i"},
                        "sessions": sessions,
                    });
                    reader.get_mut().write_all(format!("{reply}\n").as_bytes()).await.unwrap();
                });
            }
        });
    }

    #[test]
    fn view_options_come_from_the_query() {
        assert!(ViewOptions::from_query("").archived);
        assert!(ViewOptions::from_query("t=tok&machine=core").archived);
        assert!(!ViewOptions::from_query("archived=0").archived);
        assert!(!ViewOptions::from_query("machine=core&archived=0").archived);
        assert!(ViewOptions::from_query("archived=1").archived);
    }

    #[tokio::test]
    async fn archived_zero_asks_the_broker_for_active_sessions_only() {
        let dir = tempfile::tempdir_in("/tmp").unwrap();
        let seen = std::sync::Arc::default();
        archive_heavy_broker(dir.path().join("broker.sock"), 50, 12_000, true, std::sync::Arc::clone(&seen));
        let body = view_body(dir.path(), ViewOptions { archived: false }).await.unwrap();
        assert!(body.len() < 256 * 1024, "{} 字节", body.len());
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let rows = v["rows"].as_array().unwrap();
        assert_eq!(rows.len(), 50);
        assert!(rows.iter().all(|r| r.get("archived").is_none()));
        assert!(v.get("archived_truncated").is_none());
        assert_eq!(seen.lock().unwrap()[0]["include_archived"], false);

        let (status, body) = machine_view_body(dir.path(), "local", ViewOptions { archived: false }).await;
        assert_eq!(status, 200);
        assert_eq!(serde_json::from_slice::<serde_json::Value>(&body).unwrap()["rows"].as_array().unwrap().len(), 50);
    }

    #[tokio::test]
    async fn archived_zero_still_filters_when_an_old_broker_sends_everything() {
        let dir = tempfile::tempdir_in("/tmp").unwrap();
        archive_heavy_broker(dir.path().join("broker.sock"), 3, 40, false, std::sync::Arc::default());
        let body = view_body(dir.path(), ViewOptions { archived: false }).await.unwrap();
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(v["rows"].as_array().unwrap().len(), 3);
    }

    #[tokio::test]
    async fn an_oversized_view_drops_the_oldest_archived_rows_to_fit_one_frame() {
        let dir = tempfile::tempdir_in("/tmp").unwrap();
        let seen = std::sync::Arc::default();
        archive_heavy_broker(dir.path().join("broker.sock"), 50, 12_000, true, std::sync::Arc::clone(&seen));
        let body = view_body(dir.path(), ViewOptions::default()).await.unwrap();
        assert!(body.len() <= VIEW_BUDGET, "{} > {VIEW_BUDGET}", body.len());
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(v["archived_truncated"], true);
        let rows = v["rows"].as_array().unwrap();
        assert_eq!(rows.iter().filter(|r| r.get("archived").is_none()).count(), 50);
        let archived: Vec<u64> = rows.iter().filter(|r| r["archived"] == true).map(|r| r["created"].as_u64().unwrap()).collect();
        assert!(!archived.is_empty() && archived.len() < 12_000);
        assert!(!archived.contains(&0), "最旧的那条该最先丢");
        assert!(archived.contains(&11_999), "最新的归档该留着");
        assert!(seen.lock().unwrap()[0].get("include_archived").is_none(), "老客户端的请求原样不带这一格");
    }

    #[test]
    fn local_and_remotes_come_straight_from_the_run_dir() {
        let dir = tempfile::tempdir().unwrap();
        let run = dir.path();
        std::fs::write(run.join("broker.sock"), b"").unwrap();
        std::fs::write(run.join("r-dev.sock"), b"").unwrap();
        std::fs::write(run.join("r-box.sock"), b"").unwrap();
        std::fs::write(run.join("s-a3f9k2.sock"), b"").unwrap();
        assert_eq!(machines(run), vec!["box", "dev", "local"]);
    }

    #[tokio::test]
    async fn empty_or_whitespace_token_is_rejected_before_binding() {
        let dir = tempfile::tempdir().unwrap();
        for bad in ["", " ", "\t\n", "a b", " padded "] {
            assert!(
                resolve_token(dir.path(), Some(bad.to_string())).is_err(),
                "resolve_token must reject {bad:?}"
            );
            assert!(
                run("127.0.0.1:0", Some(bad.to_string()), false).await.is_err(),
                "serve::run must reject {bad:?} before starting"
            );
        }
        let (tok, path) = resolve_token(dir.path(), Some("valid-token-42".to_string())).unwrap();
        assert_eq!(tok, "valid-token-42");
        assert!(path.is_none());

        let (generated, path) = resolve_token(dir.path(), None).unwrap();
        assert_eq!(generated.len(), 32);
        assert_eq!(path.as_deref(), Some(dir.path().join("serve-token").as_path()));
    }

    #[test]
    fn default_startup_output_omits_plaintext_token_unless_explicitly_requested() {
        let addr: SocketAddr = "127.0.0.1:7100".parse().unwrap();
        let sample = "pair-value-xyz";
        let token_path = PathBuf::from("/tmp/texo-run/serve-token");
        let machine_list = vec!["local".to_string()];

        let default_file = startup_lines(addr, sample, Some(&token_path), &machine_list, false);
        let default_file_text = default_file.join("\n");
        assert!(default_file_text.contains("http://127.0.0.1:7100/"));
        assert!(!default_file_text.contains(sample));
        assert!(!default_file_text.contains("?t="));
        assert!(default_file_text.contains("--show-token"));
        assert!(default_file_text.contains(&token_path.display().to_string()));

        let default_explicit = startup_lines(addr, sample, None, &machine_list, false);
        let default_explicit_text = default_explicit.join("\n");
        assert!(default_explicit_text.contains("http://127.0.0.1:7100/"));
        assert!(!default_explicit_text.contains(sample));
        assert!(!default_explicit_text.contains("?t="));
        assert!(default_explicit_text.contains("--show-token"));

        let shown = startup_lines(addr, sample, Some(&token_path), &machine_list, true);
        let shown_text = shown.join("\n");
        assert!(shown_text.contains(&format!("http://127.0.0.1:7100/?t={sample}")));
    }

    #[tokio::test]
    async fn serve_http_auth_fails_closed_for_empty_or_wrong_tokens() {
        async fn send_request(token: &str, request: &str) -> String {
            let dir = tempfile::tempdir().unwrap();
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let addr = listener.local_addr().unwrap();
            let state = Arc::new(Serve {
                token: token.to_string(),
                run_dir: dir.path().to_path_buf(),
                uploads: Arc::new(crate::agent_input_upload::Uploads::new()),
            });
            let server = tokio::spawn(async move {
                let (stream, _) = listener.accept().await.unwrap();
                serve_one(stream, state).await.unwrap();
            });
            let mut client = TcpStream::connect(addr).await.unwrap();
            client.write_all(request.as_bytes()).await.unwrap();
            let mut response = String::new();
            client.read_to_string(&mut response).await.unwrap();
            server.await.unwrap();
            response
        }

        assert!(send_request("secret-99", "GET /ping HTTP/1.1\r\nHost: localhost\r\n\r\n").await.starts_with("HTTP/1.1 401"));
        assert!(send_request("secret-99", "GET /ping?t= HTTP/1.1\r\nHost: localhost\r\n\r\n").await.starts_with("HTTP/1.1 401"));
        assert!(send_request("secret-99", "GET /ping?t=wrong HTTP/1.1\r\nHost: localhost\r\n\r\n").await.starts_with("HTTP/1.1 401"));
        assert!(send_request("secret-99", "GET /ping?t=secret-99 HTTP/1.1\r\nHost: localhost\r\n\r\n").await.starts_with("HTTP/1.1 200"));
        assert!(send_request("secret-99", "GET /ping HTTP/1.1\r\nHost: localhost\r\nX-Texo-Token: secret-99\r\n\r\n").await.starts_with("HTTP/1.1 200"));
        assert!(send_request("", "GET /ping?t= HTTP/1.1\r\nHost: localhost\r\n\r\n").await.starts_with("HTTP/1.1 401"));
        assert!(send_request("   ", "GET /ping HTTP/1.1\r\nHost: localhost\r\nX-Texo-Token: \r\n\r\n").await.starts_with("HTTP/1.1 401"));
    }

    #[cfg(unix)]
    #[test]
    fn serve_token_is_created_atomically_with_0600_and_reused_when_private() {
        use std::os::unix::fs::PermissionsExt;

        let root = tempfile::tempdir().unwrap();
        let run_dir = root.path().join("fresh-run");

        let first = load_or_make_token(&run_dir).unwrap();
        assert_eq!(first.len(), 32);

        let dir_mode = std::fs::symlink_metadata(&run_dir).unwrap().permissions().mode() & 0o777;
        assert_eq!(dir_mode, 0o700);

        let path = run_dir.join("serve-token");
        let meta = std::fs::symlink_metadata(&path).unwrap();
        assert!(meta.file_type().is_file());
        assert_eq!(meta.permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), first);

        let mut entries: Vec<_> = std::fs::read_dir(&run_dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        entries.sort();
        assert_eq!(
            entries,
            vec!["serve-token".to_string(), "serve-token.lock".to_string()]
        );

        let lock_meta = std::fs::symlink_metadata(run_dir.join("serve-token.lock")).unwrap();
        assert!(lock_meta.file_type().is_file());
        assert_eq!(lock_meta.permissions().mode() & 0o777, 0o600);

        let second = load_or_make_token(&run_dir).unwrap();
        assert_eq!(second, first);
    }

    #[cfg(unix)]
    #[test]
    fn serve_token_with_broad_0644_permissions_is_rotated_atomically_to_0600() {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};

        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("serve-token");
        let legacy_value = "legacy-wide-value-must-not-be-reused";
        std::fs::write(&path, legacy_value).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        let old_ino = std::fs::symlink_metadata(&path).unwrap().ino();

        let rotated = load_or_make_token(dir.path()).unwrap();
        assert_eq!(rotated.len(), 32);
        assert_ne!(rotated, legacy_value);

        let meta = std::fs::symlink_metadata(&path).unwrap();
        assert!(meta.file_type().is_file());
        assert_eq!(meta.permissions().mode() & 0o777, 0o600);
        assert_ne!(meta.ino(), old_ino);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), rotated);

        let mut entries: Vec<_> = std::fs::read_dir(dir.path())
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        entries.sort();
        assert_eq!(
            entries,
            vec!["serve-token".to_string(), "serve-token.lock".to_string()]
        );
    }

    #[cfg(unix)]
    #[test]
    fn symlink_and_non_regular_or_foreign_owner_serve_token_fail_closed() {
        use std::os::unix::fs::{PermissionsExt, symlink};

        let dir = tempfile::tempdir().unwrap();
        let target = dir.path().join("outside-target");
        let target_value = "outside-target-must-stay-untouched";
        std::fs::write(&target, target_value).unwrap();
        std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o600)).unwrap();

        let link_path = dir.path().join("serve-token");
        symlink(&target, &link_path).unwrap();
        let err = resolve_token(dir.path(), None).unwrap_err();
        assert!(err.to_string().contains("symlink"), "{err:#}");
        assert_eq!(std::fs::read_to_string(&target).unwrap(), target_value);

        let dangling_dir = tempfile::tempdir().unwrap();
        symlink(dangling_dir.path().join("missing"), dangling_dir.path().join("serve-token")).unwrap();
        let err = resolve_token(dangling_dir.path(), None).unwrap_err();
        assert!(err.to_string().contains("symlink"), "{err:#}");

        let subdir_case = tempfile::tempdir().unwrap();
        std::fs::create_dir(subdir_case.path().join("serve-token")).unwrap();
        let err = resolve_token(subdir_case.path(), None).unwrap_err();
        assert!(err.to_string().contains("non-regular"), "{err:#}");

        let uid = rustix::process::getuid().as_raw();
        assert!(check_token_owner(&link_path, uid, uid).is_ok());
        assert!(check_token_owner(&link_path, uid.wrapping_add(1), uid).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn symlink_or_non_directory_run_dir_fails_closed() {
        use std::os::unix::fs::{PermissionsExt, symlink};

        let root = tempfile::tempdir().unwrap();
        let real_dir = root.path().join("real-target-dir");
        std::fs::create_dir(&real_dir).unwrap();
        std::fs::set_permissions(&real_dir, std::fs::Permissions::from_mode(0o755)).unwrap();

        let link_run_dir = root.path().join("symlink-run");
        symlink(&real_dir, &link_run_dir).unwrap();

        let err = resolve_token(&link_run_dir, None).unwrap_err();
        assert!(err.to_string().contains("symlink"), "{err:#}");
        assert_eq!(
            std::fs::symlink_metadata(&real_dir).unwrap().permissions().mode() & 0o777,
            0o755
        );
        assert!(!real_dir.join("serve-token").exists());
        assert!(!real_dir.join("serve-token.lock").exists());

        // Trailing slash on a symlink path must also be rejected.
        let link_with_slash = PathBuf::from(format!("{}/", link_run_dir.display()));
        let err = resolve_token(&link_with_slash, None).unwrap_err();
        assert!(err.to_string().contains("symlink"), "{err:#}");

        let dangling_run_dir = root.path().join("dangling-run");
        symlink(root.path().join("does-not-exist"), &dangling_run_dir).unwrap();
        let err = resolve_token(&dangling_run_dir, None).unwrap_err();
        assert!(err.to_string().contains("symlink"), "{err:#}");

        let file_run_dir = root.path().join("file-not-dir");
        std::fs::write(&file_run_dir, b"not-a-dir").unwrap();
        let err = resolve_token(&file_run_dir, None).unwrap_err();
        assert!(err.to_string().contains("non-directory"), "{err:#}");

        let lock_symlink_dir = tempfile::tempdir().unwrap();
        let outside_lock_target = root.path().join("outside-lock");
        std::fs::write(&outside_lock_target, b"untouched").unwrap();
        symlink(&outside_lock_target, lock_symlink_dir.path().join("serve-token.lock")).unwrap();
        assert!(resolve_token(lock_symlink_dir.path(), None).is_err());
        assert_eq!(std::fs::read(&outside_lock_target).unwrap(), b"untouched");

        let lock_dangling_dir = tempfile::tempdir().unwrap();
        symlink(
            root.path().join("missing-lock-target"),
            lock_dangling_dir.path().join("serve-token.lock"),
        )
        .unwrap();
        assert!(resolve_token(lock_dangling_dir.path(), None).is_err());

        let uid = rustix::process::getuid().as_raw();
        assert!(check_run_dir_owner(&real_dir, uid, uid).is_ok());
        assert!(check_run_dir_owner(&real_dir, uid.wrapping_add(1), uid).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn existing_permissive_run_dir_0755_is_tightened_to_0700_and_writes_0600_token() {
        use std::os::unix::fs::PermissionsExt;

        let root = tempfile::tempdir().unwrap();
        let run_dir = root.path().join("existing-run");
        std::fs::create_dir(&run_dir).unwrap();
        std::fs::set_permissions(&run_dir, std::fs::Permissions::from_mode(0o755)).unwrap();
        assert_eq!(
            std::fs::symlink_metadata(&run_dir).unwrap().permissions().mode() & 0o777,
            0o755
        );

        let created = load_or_make_token(&run_dir).unwrap();
        assert_eq!(created.len(), 32);
        assert_eq!(
            std::fs::symlink_metadata(&run_dir).unwrap().permissions().mode() & 0o777,
            0o700
        );

        let path = run_dir.join("serve-token");
        let meta = std::fs::symlink_metadata(&path).unwrap();
        assert!(meta.file_type().is_file());
        assert_eq!(meta.permissions().mode() & 0o777, 0o600);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), created);

        // Widening parent dir again before reloading must re-tighten it to 0700 on load.
        std::fs::set_permissions(&run_dir, std::fs::Permissions::from_mode(0o755)).unwrap();
        let reloaded = load_or_make_token(&run_dir).unwrap();
        assert_eq!(reloaded, created);
        assert_eq!(
            std::fs::symlink_metadata(&run_dir).unwrap().permissions().mode() & 0o777,
            0o700
        );
    }

    #[cfg(unix)]
    #[test]
    fn concurrent_token_load_or_make_returns_consistent_token_matching_disk() {
        use std::os::unix::fs::PermissionsExt;
        use std::sync::Barrier;

        for round in 0..8 {
            let root = tempfile::tempdir().unwrap();
            let run_dir = root.path().join(format!("race-{round}"));
            if round % 2 == 1 {
                std::fs::create_dir(&run_dir).unwrap();
                std::fs::set_permissions(&run_dir, std::fs::Permissions::from_mode(0o755)).unwrap();
                let path = run_dir.join("serve-token");
                std::fs::write(&path, "legacy-wide-value-must-rotate").unwrap();
                std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
            }

            let barrier = Arc::new(Barrier::new(4));
            let handles: Vec<_> = (0..4)
                .map(|_| {
                    let barrier = Arc::clone(&barrier);
                    let dir = run_dir.clone();
                    std::thread::spawn(move || {
                        barrier.wait();
                        load_or_make_token(&dir).unwrap()
                    })
                })
                .collect();

            let results: Vec<String> = handles.into_iter().map(|h| h.join().unwrap()).collect();
            let on_disk = std::fs::read_to_string(run_dir.join("serve-token")).unwrap();
            assert_eq!(on_disk.len(), 32);
            assert_ne!(on_disk, "legacy-wide-value-must-rotate");
            for value in &results {
                assert_eq!(value, &on_disk);
            }
            assert_eq!(
                std::fs::symlink_metadata(&run_dir).unwrap().permissions().mode() & 0o777,
                0o700
            );
            assert_eq!(
                std::fs::symlink_metadata(run_dir.join("serve-token"))
                    .unwrap()
                    .permissions()
                    .mode()
                    & 0o777,
                0o600
            );
        }
    }
}
