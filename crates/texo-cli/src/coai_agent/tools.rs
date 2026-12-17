use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::process::Stdio;

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncReadExt};
use tokio::process::Command;
use tokio::sync::watch;

const MAX_READ_BYTES: u64 = 256 * 1024;
const MAX_PATCH_BYTES: usize = 512 * 1024;
const MAX_PROCESS_OUTPUT: usize = 128 * 1024;
const MAX_SEARCH_FILES: usize = 2_000;
const MAX_SEARCH_MATCHES: usize = 300;
const MAX_FETCH_BYTES: usize = 256 * 1024;
const FETCH_TIMEOUT_SECONDS: u64 = 30;
const FETCH_USER_AGENT: &str = "texo-agent/1.0";

#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) struct ToolCall {
    pub call_id: String,
    pub name: String,
    pub arguments: Value,
}

pub(super) enum ToolRun {
    Completed { output: String, success: bool },
    Cancelled,
}

impl ToolRun {
    fn success(value: Value) -> Self {
        let success = value.get("ok").and_then(Value::as_bool).unwrap_or(true);
        Self::Completed {
            output: value.to_string(),
            success,
        }
    }

    fn failure(error: impl std::fmt::Display) -> Self {
        Self::Completed {
            output: json!({"ok": false, "error": error.to_string()}).to_string(),
            success: false,
        }
    }
}

pub(super) fn definitions() -> Vec<Value> {
    vec![
        function(
            "read_file",
            "Read a UTF-8 text file inside the session working directory, or an uploaded attachment at its supplied absolute path. Use null line bounds for the whole file.",
            json!({
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "start_line": {"type": ["integer", "null"]},
                    "end_line": {"type": ["integer", "null"]}
                },
                "required": ["path", "start_line", "end_line"],
                "additionalProperties": false
            }),
        ),
        function(
            "list_files",
            "List files and directories inside the session working directory. Recursive listings are capped.",
            json!({
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "recursive": {"type": "boolean"}
                },
                "required": ["path", "recursive"],
                "additionalProperties": false
            }),
        ),
        function(
            "search_text",
            "Search UTF-8 files for a literal string inside the session working directory.",
            json!({
                "type": "object",
                "properties": {
                    "query": {"type": "string"},
                    "path": {"type": "string"},
                    "case_sensitive": {"type": "boolean"}
                },
                "required": ["query", "path", "case_sensitive"],
                "additionalProperties": false
            }),
        ),
        function(
            "git_status",
            "Show the current repository status and branch without changing anything.",
            json!({
                "type": "object",
                "properties": {},
                "required": [],
                "additionalProperties": false
            }),
        ),
        function(
            "apply_patch",
            "Make one concurrency-safe exact text replacement in a file. An empty old_text creates a new file only when it does not exist. Requires user approval.",
            json!({
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "old_text": {"type": "string"},
                    "new_text": {"type": "string"}
                },
                "required": ["path", "old_text", "new_text"],
                "additionalProperties": false
            }),
        ),
        function(
            "web_fetch",
            "Fetch a public http(s) URL and return the text body (HTML and JSON are fine). Read-only, capped size and time. Requires user approval.",
            json!({
                "type": "object",
                "properties": {
                    "url": {"type": "string"}
                },
                "required": ["url"],
                "additionalProperties": false
            }),
        ),
        function(
            "shell",
            "Run a shell command in the session working directory. Use it for builds, tests, and operations not covered by a narrower tool. Requires user approval.",
            json!({
                "type": "object",
                "properties": {
                    "command": {"type": "string"},
                    "timeout_seconds": {"type": "integer", "minimum": 1, "maximum": 600}
                },
                "required": ["command", "timeout_seconds"],
                "additionalProperties": false
            }),
        ),
    ]
}

fn function(name: &str, description: &str, parameters: Value) -> Value {
    json!({
        "type": "function",
        "name": name,
        "description": description,
        "strict": true,
        "parameters": parameters
    })
}

pub(super) fn requires_approval(name: &str) -> bool {
    matches!(name, "apply_patch" | "shell" | "web_fetch")
}

pub(super) fn approval_summary(call: &ToolCall) -> String {
    let arg = |name: &str| call.arguments.get(name).and_then(Value::as_str);
    match call.name.as_str() {
        "shell" => arg("command")
            .unwrap_or("Run shell command")
            .chars()
            .take(500)
            .collect(),
        "apply_patch" => format!("Modify {}", arg("path").unwrap_or("file")),
        "web_fetch" => format!(
            "Fetch {}",
            arg("url").unwrap_or("web page").chars().take(300).collect::<String>()
        ),
        "read_file" => format!("Read {}", arg("path").unwrap_or("file")),
        "list_files" => format!("List {}", arg("path").unwrap_or("directory")),
        "search_text" => format!("Search {}", arg("query").unwrap_or("text")),
        "git_status" => "git status".to_owned(),
        other => other.to_owned(),
    }
}

pub(super) fn display_output(name: &str, output: &str) -> String {
    let Ok(value) = serde_json::from_str::<Value>(output) else {
        return clip_display(output);
    };
    if let Some(error) = value.get("error").and_then(Value::as_str) {
        let mut text = error.to_owned();
        append_streams(&mut text, &value);
        return clip_display(&text);
    }
    let text = match name {
        "read_file" => format!(
            "{} · {} lines total",
            value["path"].as_str().unwrap_or("?"),
            value["total_lines"].as_u64().unwrap_or(0)
        ),
        "list_files" => format!(
            "{} · {} items{}",
            value["path"].as_str().unwrap_or("?"),
            value["entries"].as_array().map_or(0, Vec::len),
            if value["truncated"].as_bool() == Some(true) {
                "(truncated)"
            } else {
                ""
            }
        ),
        "search_text" => {
            let matches = value["matches"].as_array().cloned().unwrap_or_default();
            let mut text = format!(
                "{} matches · {} files searched{}",
                matches.len(),
                value["files_searched"].as_u64().unwrap_or(0),
                if value["truncated"].as_bool() == Some(true) {
                    "(truncated)"
                } else {
                    ""
                }
            );
            for item in matches.iter().take(10) {
                text.push_str(&format!(
                    "\n{}:{}",
                    item["path"].as_str().unwrap_or("?"),
                    item["line"].as_u64().unwrap_or(0)
                ));
            }
            if matches.len() > 10 {
                text.push_str(&format!("\n… {} more matches", matches.len() - 10));
            }
            text
        }
        "apply_patch" => format!(
            "Wrote {} ({} bytes)",
            value["path"].as_str().unwrap_or("?"),
            value["bytes"].as_u64().unwrap_or(0)
        ),
        "web_fetch" => format!(
            "HTTP {} · {} KiB{}",
            value["status"].as_u64().unwrap_or(0),
            value["body"].as_str().map_or(0, str::len) / 1024,
            if value["truncated"].as_bool() == Some(true) {
                "(truncated)"
            } else {
                ""
            }
        ),
        "shell" | "git_status" => {
            let mut text = match value["exit_code"].as_i64() {
                Some(0) | None => String::new(),
                Some(code) => format!("Exit code {code}"),
            };
            append_streams(&mut text, &value);
            if text.is_empty() {
                text = "(no output)".to_owned();
            }
            text
        }
        _ => return clip_display(output),
    };
    clip_display(&text)
}

fn append_streams(text: &mut String, value: &Value) {
    for (key, label) in [("stdout", None), ("stderr", Some("[stderr]"))] {
        let stream = value[key].as_str().map(str::trim_end).unwrap_or("");
        if stream.is_empty() {
            continue;
        }
        if !text.is_empty() {
            text.push('\n');
        }
        if let Some(label) = label {
            text.push_str(label);
            text.push('\n');
        }
        text.push_str(stream);
    }
    if value["truncated"].as_bool() == Some(true) {
        if !text.is_empty() {
            text.push('\n');
        }
        text.push_str("(output truncated)");
    }
}

fn clip_display(text: &str) -> String {
    const MAX_DISPLAY_CHARS: usize = 2_000;
    let mut clipped: String = text.chars().take(MAX_DISPLAY_CHARS).collect();
    if clipped.len() < text.len() {
        clipped.push('…');
    }
    clipped
}

pub(super) async fn execute(
    call: &ToolCall,
    root: &Path,
    cancel: watch::Receiver<bool>,
) -> ToolRun {
    let result = match call.name.as_str() {
        "read_file" => read_file(&call.arguments, root).await,
        "list_files" => list_files(&call.arguments, root).await,
        "search_text" => search_text(&call.arguments, root).await,
        "git_status" => git_status(root, cancel).await,
        "apply_patch" => apply_patch(&call.arguments, root).await,
        "shell" => shell(&call.arguments, root, cancel).await,
        "web_fetch" => web_fetch(&call.arguments, cancel).await,
        name => return ToolRun::failure(format!("Unknown tool {name}")),
    };
    match result {
        Ok(ToolResult::Value(value)) => ToolRun::success(value),
        Ok(ToolResult::Cancelled) => ToolRun::Cancelled,
        Err(error) => ToolRun::failure(format!("{error:#}")),
    }
}

enum ToolResult {
    Value(Value),
    Cancelled,
}

async fn read_file(args: &Value, root: &Path) -> Result<ToolResult> {
    let path = existing_path(root, required_str(args, "path")?)?;
    let metadata = tokio::fs::metadata(&path).await?;
    if !metadata.is_file() {
        bail!("Not a regular file: {}", display(root, &path));
    }
    if metadata.len() > MAX_READ_BYTES {
        bail!("File exceeds {} KiB; narrow the target", MAX_READ_BYTES / 1024);
    }
    let raw = tokio::fs::read(&path).await?;
    if raw.contains(&0) {
        bail!("Binary file; read_file only reads text");
    }
    let text = String::from_utf8(raw).context("File is not UTF-8 text")?;
    let start = optional_usize(args, "start_line")?.unwrap_or(1).max(1);
    let end = optional_usize(args, "end_line")?.unwrap_or(usize::MAX);
    if end < start {
        bail!("end_line must not be less than start_line");
    }
    let lines: Vec<String> = text
        .lines()
        .enumerate()
        .filter(|(index, _)| {
            let line = index + 1;
            line >= start && line <= end
        })
        .map(|(index, line)| format!("{:>6}\t{line}", index + 1))
        .collect();
    Ok(ToolResult::Value(json!({
        "ok": true,
        "path": display(root, &path),
        "content": lines.join("\n"),
        "total_lines": text.lines().count()
    })))
}

async fn list_files(args: &Value, root: &Path) -> Result<ToolResult> {
    let start = existing_path(root, required_str(args, "path")?)?;
    let recursive = required_bool(args, "recursive")?;
    let mut queue = VecDeque::from([start.clone()]);
    let mut entries = Vec::new();
    while let Some(directory) = queue.pop_front() {
        let mut reader = tokio::fs::read_dir(&directory).await?;
        while let Some(entry) = reader.next_entry().await? {
            if entries.len() >= 500 {
                break;
            }
            let file_type = entry.file_type().await?;
            let path = entry.path();
            let kind = if file_type.is_dir() {
                "directory"
            } else if file_type.is_symlink() {
                "symlink"
            } else {
                "file"
            };
            entries.push(json!({"path": display(root, &path), "kind": kind}));
            if recursive && file_type.is_dir() && entry.file_name() != ".git" && queue.len() < 500 {
                queue.push_back(path);
            }
        }
        if !recursive || entries.len() >= 500 {
            break;
        }
    }
    entries.sort_by_key(|item| item["path"].as_str().unwrap_or("").to_owned());
    Ok(ToolResult::Value(json!({
        "ok": true,
        "path": display(root, &start),
        "entries": entries,
        "truncated": entries.len() >= 500
    })))
}

async fn search_text(args: &Value, root: &Path) -> Result<ToolResult> {
    let query = required_str(args, "query")?;
    if query.is_empty() {
        bail!("query must not be empty");
    }
    let case_sensitive = required_bool(args, "case_sensitive")?;
    let start = existing_path(root, required_str(args, "path")?)?;
    let needle = if case_sensitive {
        query.to_owned()
    } else {
        query.to_lowercase()
    };
    let mut queue = VecDeque::from([start]);
    let mut files = 0usize;
    let mut matches = Vec::new();
    while let Some(path) = queue.pop_front() {
        let metadata = tokio::fs::symlink_metadata(&path).await?;
        if metadata.file_type().is_symlink() {
            continue;
        }
        if metadata.is_dir() {
            if path.file_name().and_then(|s| s.to_str()) == Some(".git") {
                continue;
            }
            let mut reader = tokio::fs::read_dir(path).await?;
            while let Some(entry) = reader.next_entry().await? {
                queue.push_back(entry.path());
            }
            continue;
        }
        if !metadata.is_file() || metadata.len() > 1024 * 1024 {
            continue;
        }
        files += 1;
        if files > MAX_SEARCH_FILES {
            break;
        }
        let raw = tokio::fs::read(&path).await?;
        if raw.contains(&0) {
            continue;
        }
        let Ok(text) = String::from_utf8(raw) else {
            continue;
        };
        for (index, line) in text.lines().enumerate() {
            let haystack = if case_sensitive {
                line.to_owned()
            } else {
                line.to_lowercase()
            };
            if haystack.contains(&needle) {
                matches.push(json!({
                    "path": display(root, &path),
                    "line": index + 1,
                    "text": line.chars().take(500).collect::<String>()
                }));
                if matches.len() >= MAX_SEARCH_MATCHES {
                    break;
                }
            }
        }
        if matches.len() >= MAX_SEARCH_MATCHES {
            break;
        }
    }
    Ok(ToolResult::Value(json!({
        "ok": true,
        "matches": matches,
        "files_searched": files.min(MAX_SEARCH_FILES),
        "truncated": files > MAX_SEARCH_FILES || matches.len() >= MAX_SEARCH_MATCHES
    })))
}

async fn git_status(root: &Path, cancel: watch::Receiver<bool>) -> Result<ToolResult> {
    run_process(
        "git",
        &[
            "-C",
            root.to_string_lossy().as_ref(),
            "status",
            "--short",
            "--branch",
        ],
        root,
        20,
        cancel,
    )
    .await
}

async fn apply_patch(args: &Value, root: &Path) -> Result<ToolResult> {
    let relative = required_str(args, "path")?;
    let old = required_str(args, "old_text")?;
    let new = required_str(args, "new_text")?;
    if old.len() + new.len() > MAX_PATCH_BYTES {
        bail!("patch exceeds {} KiB", MAX_PATCH_BYTES / 1024);
    }
    let path = writable_path(root, relative)?;
    let original_permissions = tokio::fs::metadata(&path)
        .await
        .ok()
        .map(|meta| meta.permissions());
    let current = match tokio::fs::read_to_string(&path).await {
        Ok(text) => Some(text),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => None,
        Err(error) => return Err(error.into()),
    };
    let next = match current {
        None if old.is_empty() => new.to_owned(),
        None => bail!("File does not exist; old_text must be empty to create it"),
        Some(_) if old.is_empty() => bail!("File already exists; empty old_text cannot overwrite it"),
        Some(text) => {
            let count = text.match_indices(old).count();
            if count != 1 {
                bail!("old_text must match exactly once; found {count} matches");
            }
            text.replacen(old, new, 1)
        }
    };
    let temporary = path.with_extension(format!("coai-new-{:016x}", rand::random::<u64>()));
    tokio::fs::write(&temporary, next.as_bytes()).await?;
    if let Some(permissions) = original_permissions {
        tokio::fs::set_permissions(&temporary, permissions).await?;
    }
    if let Err(error) = tokio::fs::rename(&temporary, &path).await {
        let _ = tokio::fs::remove_file(&temporary).await;
        return Err(error.into());
    }
    Ok(ToolResult::Value(json!({
        "ok": true,
        "path": display(root, &path),
        "bytes": next.len()
    })))
}

async fn shell(args: &Value, root: &Path, cancel: watch::Receiver<bool>) -> Result<ToolResult> {
    let command = required_str(args, "command")?;
    let timeout = required_u64(args, "timeout_seconds")?.clamp(1, 600);
    run_process("/bin/sh", &["-lc", command], root, timeout, cancel).await
}

///
///
async fn web_fetch(args: &Value, mut cancel: watch::Receiver<bool>) -> Result<ToolResult> {
    let raw = required_str(args, "url")?;
    let url = reqwest::Url::parse(raw).with_context(|| format!("Invalid URL: {raw}"))?;
    if !matches!(url.scheme(), "http" | "https") {
        bail!("Only http / https are supported; received {}", url.scheme());
    }
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(FETCH_TIMEOUT_SECONDS))
        .redirect(reqwest::redirect::Policy::limited(5))
        .user_agent(FETCH_USER_AGENT)
        .build()
        .context("Failed to create HTTP client")?;
    let fetch = async {
        let mut response = client.get(url).send().await.context("Request failed")?;
        let status = response.status().as_u16();
        let content_type = response
            .headers()
            .get(reqwest::header::CONTENT_TYPE)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_string();
        let mut body = Vec::new();
        let mut truncated = false;
        while let Some(chunk) = response.chunk().await.context("Failed to read response")? {
            let room = MAX_FETCH_BYTES.saturating_sub(body.len());
            body.extend_from_slice(&chunk[..chunk.len().min(room)]);
            if chunk.len() > room {
                truncated = true;
                break;
            }
        }
        anyhow::Ok((status, content_type, body, truncated))
    };
    let (status, content_type, body, truncated) = tokio::select! {
        result = fetch => result?,
        _ = wait_cancelled(&mut cancel) => return Ok(ToolResult::Cancelled),
    };
    if body.contains(&0) {
        bail!("Response is binary ({content_type}); web_fetch only reads text");
    }
    Ok(ToolResult::Value(json!({
        "ok": (200..300).contains(&status),
        "status": status,
        "content_type": content_type,
        "body": String::from_utf8_lossy(&body),
        "truncated": truncated
    })))
}

async fn run_process(
    program: &str,
    args: &[&str],
    root: &Path,
    timeout_seconds: u64,
    mut cancel: watch::Receiver<bool>,
) -> Result<ToolResult> {
    let mut command = Command::new(program);
    command
        .args(args)
        .current_dir(root)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .process_group(0);
    let mut child = command
        .spawn()
        .with_context(|| format!("Failed to start {program}"))?;
    let pid = child.id();
    let stdout = child.stdout.take().context("Cannot obtain stdout")?;
    let stderr = child.stderr.take().context("Cannot obtain stderr")?;
    let stdout_task = tokio::spawn(drain_limited(stdout));
    let stderr_task = tokio::spawn(drain_limited(stderr));

    enum Exit {
        Status(std::process::ExitStatus),
        Cancelled,
        TimedOut,
    }
    let exit = tokio::select! {
        status = child.wait() => Exit::Status(status?),
        _ = wait_cancelled(&mut cancel) => Exit::Cancelled,
        _ = tokio::time::sleep(std::time::Duration::from_secs(timeout_seconds)) => Exit::TimedOut,
    };
    if !matches!(exit, Exit::Status(_)) {
        if let Some(pid) = pid.and_then(|raw| rustix::process::Pid::from_raw(raw as i32)) {
            let _ = rustix::process::kill_process_group(pid, rustix::process::Signal::KILL);
        }
        let _ = child.kill().await;
        let _ = child.wait().await;
    }
    let (stdout, stdout_truncated) = stdout_task.await.context("stdout collection task panicked")??;
    let (stderr, stderr_truncated) = stderr_task.await.context("stderr collection task panicked")??;
    match exit {
        Exit::Cancelled => Ok(ToolResult::Cancelled),
        Exit::TimedOut => Ok(ToolResult::Value(json!({
            "ok": false,
            "error": format!("Command exceeded {timeout_seconds} seconds and was terminated"),
            "stdout": String::from_utf8_lossy(&stdout),
            "stderr": String::from_utf8_lossy(&stderr),
            "truncated": stdout_truncated || stderr_truncated
        }))),
        Exit::Status(status) => Ok(ToolResult::Value(json!({
            "ok": status.success(),
            "exit_code": status.code(),
            "stdout": String::from_utf8_lossy(&stdout),
            "stderr": String::from_utf8_lossy(&stderr),
            "truncated": stdout_truncated || stderr_truncated
        }))),
    }
}

async fn drain_limited(mut reader: impl AsyncRead + Unpin) -> Result<(Vec<u8>, bool)> {
    let mut kept = Vec::new();
    let mut truncated = false;
    let mut buffer = [0u8; 8192];
    loop {
        let count = reader.read(&mut buffer).await?;
        if count == 0 {
            break;
        }
        let room = MAX_PROCESS_OUTPUT.saturating_sub(kept.len());
        kept.extend_from_slice(&buffer[..count.min(room)]);
        if count > room {
            truncated = true;
        }
    }
    Ok((kept, truncated))
}

async fn wait_cancelled(cancel: &mut watch::Receiver<bool>) {
    if *cancel.borrow() {
        return;
    }
    while cancel.changed().await.is_ok() {
        if *cancel.borrow() {
            return;
        }
    }
}

fn existing_path(root: &Path, requested: &str) -> Result<PathBuf> {
    let candidate = candidate(root, requested);
    let canonical = candidate
        .canonicalize()
        .with_context(|| format!("Path does not exist: {}", candidate.display()))?;
    ensure_inside(root, canonical)
}

fn writable_path(root: &Path, requested: &str) -> Result<PathBuf> {
    let candidate = candidate(root, requested);
    if candidate.exists() {
        return existing_path(root, requested);
    }
    let parent = candidate.parent().context("Target has no parent directory")?;
    let parent = parent
        .canonicalize()
        .with_context(|| format!("Parent directory does not exist: {}", parent.display()))?;
    ensure_inside(root, parent.clone())?;
    let name = candidate.file_name().context("Target has no filename")?;
    Ok(parent.join(name))
}

fn candidate(root: &Path, requested: &str) -> PathBuf {
    let path = Path::new(requested);
    if path.is_absolute() {
        path.to_owned()
    } else {
        root.join(path)
    }
}

fn ensure_inside(root: &Path, path: PathBuf) -> Result<PathBuf> {
    if path == root || path.starts_with(root) {
        Ok(path)
    } else {
        bail!("Path escapes session working directory: {}", path.display())
    }
}

fn display(root: &Path, path: &Path) -> String {
    path.strip_prefix(root)
        .unwrap_or(path)
        .to_string_lossy()
        .to_string()
}

fn required_str<'a>(args: &'a Value, name: &str) -> Result<&'a str> {
    args.get(name)
        .and_then(Value::as_str)
        .with_context(|| format!("Argument {name} must be a string"))
}

fn required_bool(args: &Value, name: &str) -> Result<bool> {
    args.get(name)
        .and_then(Value::as_bool)
        .with_context(|| format!("Argument {name} must be a boolean"))
}

fn required_u64(args: &Value, name: &str) -> Result<u64> {
    args.get(name)
        .and_then(Value::as_u64)
        .with_context(|| format!("Argument {name} must be a positive integer"))
}

fn optional_usize(args: &Value, name: &str) -> Result<Option<usize>> {
    match args.get(name) {
        Some(Value::Null) | None => Ok(None),
        Some(value) => value
            .as_u64()
            .map(|value| Some(value as usize))
            .with_context(|| format!("Argument {name} must be a positive integer or null")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn exact_patch_creates_and_replaces_but_never_guesses() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let create = json!({"path":"a.txt","old_text":"","new_text":"one\ntwo\n"});
        assert!(matches!(
            apply_patch(&create, &root).await.unwrap(),
            ToolResult::Value(_)
        ));
        let replace = json!({"path":"a.txt","old_text":"two","new_text":"three"});
        assert!(matches!(
            apply_patch(&replace, &root).await.unwrap(),
            ToolResult::Value(_)
        ));
        assert_eq!(
            tokio::fs::read_to_string(root.join("a.txt")).await.unwrap(),
            "one\nthree\n"
        );
        let ambiguous = json!({"path":"a.txt","old_text":"e","new_text":"x"});
        assert!(apply_patch(&ambiguous, &root).await.is_err());
    }

    #[tokio::test]
    async fn cancelling_shell_kills_the_running_process_group() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let call = ToolCall {
            call_id: "cancel-me".into(),
            name: "shell".into(),
            arguments: json!({"command":"sleep 30","timeout_seconds":60}),
        };
        let (cancel_tx, cancel_rx) = watch::channel(false);
        let run = tokio::spawn(async move { execute(&call, &root, cancel_rx).await });
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        cancel_tx.send(true).unwrap();
        let result = tokio::time::timeout(std::time::Duration::from_secs(2), run)
            .await
            .expect("shell cancellation timed out")
            .unwrap();
        assert!(matches!(result, ToolRun::Cancelled));
    }

    #[test]
    fn paths_cannot_escape_the_working_directory() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        assert!(writable_path(&root, "../outside").is_err());
        assert!(
            writable_path(&root, "inside.txt")
                .unwrap()
                .starts_with(&root)
        );
    }

    #[test]
    fn display_output_shows_humans_text_not_wire_json() {
        let ok = json!({"ok": true, "exit_code": 0, "stdout": "a\nb\n", "stderr": "", "truncated": false});
        assert_eq!(display_output("shell", &ok.to_string()), "a\nb");
        let bad = json!({"ok": false, "exit_code": 2, "stdout": "", "stderr": "boom\n", "truncated": false});
        assert_eq!(
            display_output("shell", &bad.to_string()),
            "Exit code 2\n[stderr]\nboom"
        );
        let quiet = json!({"ok": true, "exit_code": 0, "stdout": "", "stderr": "", "truncated": false});
        assert_eq!(display_output("shell", &quiet.to_string()), "(no output)");
        let timeout =
            json!({"ok": false, "error": "命令超过 5 秒，已终止", "stdout": "部分输出", "stderr": "", "truncated": true});
        assert_eq!(
            display_output("shell", &timeout.to_string()),
            "命令超过 5 秒，已终止\n部分输出\n(output truncated)"
        );
        let read = json!({"ok": true, "path": "src/main.rs", "content": "     1\tfn main() {}", "total_lines": 42});
        assert_eq!(
            display_output("read_file", &read.to_string()),
            "src/main.rs · 42 lines total"
        );
        let patch = json!({"ok": true, "path": "a.txt", "bytes": 9});
        assert_eq!(
            display_output("apply_patch", &patch.to_string()),
            "Wrote a.txt (9 bytes)"
        );
        let search = json!({"ok": true, "matches": [{"path": "a.rs", "line": 3, "text": "hit"}], "files_searched": 7, "truncated": false});
        assert_eq!(
            display_output("search_text", &search.to_string()),
            "1 matches · 7 files searched\na.rs:3"
        );
        assert_eq!(display_output("mystery", "raw text"), "raw text");
        let cancelled = json!({"ok": false, "error": "工具执行已取消"});
        assert_eq!(
            display_output("shell", &cancelled.to_string()),
            "工具执行已取消"
        );
    }

    #[test]
    fn all_function_schemas_are_strict() {
        for tool in definitions() {
            assert_eq!(tool["strict"], true);
            assert_eq!(tool["parameters"]["additionalProperties"], false);
        }
    }

    #[test]
    fn web_fetch_uses_texo_user_agent() {
        assert_eq!(FETCH_USER_AGENT, "texo-agent/1.0");
    }
}
