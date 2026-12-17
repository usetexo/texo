//! Session-owned file evidence from the session's own append-only journal.
//! Filesystem notifications refresh Git status; they never establish ownership.
use std::collections::{HashMap, HashSet};
use std::io::{BufRead, Seek, SeekFrom};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use texo_proto::Session;
use texo_proto::model::FileChangeCursor;
use serde::Deserialize;

const READ_BUDGET: u64 = 4 * 1024 * 1024;
const MAX_LINE: u64 = 16 * 1024 * 1024;
const MAX_RECEIPTS: usize = 2048;
const MAX_REPOS: usize = 128;

#[derive(Default, Deserialize)]
struct Event {
    #[serde(default)]
    seq: u64,
    #[serde(rename = "type", default)]
    kind: String,
    #[serde(default)]
    session_id: Option<String>,
    #[serde(default)]
    call_id: Option<String>,
    #[serde(default)]
    name: Option<String>,
    #[serde(default)]
    summary: Option<String>,
    #[serde(default)]
    cwd: Option<PathBuf>,
    #[serde(default)]
    success: Option<bool>,
    #[serde(default)]
    output: Option<String>,
    #[serde(default)]
    changed_files: Option<Vec<String>>,
}

#[derive(Clone, Debug, Hash, PartialEq, Eq)]
struct Push {
    remote: String,
    old: String,
    new: String,
}

#[derive(Clone)]
struct Receipt {
    sequence: u64,
    push: Push,
    cwd: Option<PathBuf>,
}

enum Pending {
    Patch(Vec<String>),
    Push(Option<PathBuf>),
}

#[derive(Default)]
struct Journal {
    file_id: Option<(u64, u64)>,
    offset: u64,
    generation: String,
    sequence: u64,
    own: bool,
    seen_own: bool,
    pending: HashMap<String, Pending>,
    paths: Vec<(u64, String)>,
    receipts: Vec<Receipt>,
    #[cfg(test)]
    bytes_read: u64,
}

fn remember(paths: &mut Vec<(u64, String)>, sequence: u64, path: String) {
    if path.len() > 4096 || !Path::new(&path).is_absolute() {
        return;
    }
    paths.retain(|(_, p)| p != &path);
    paths.push((sequence, path));
    if paths.len() > texo_proto::model::MAX_TOUCHED {
        paths.remove(0);
    }
}

fn patch_paths(summary: &str) -> Vec<String> {
    summary
        .lines()
        .filter_map(|line| {
            ["新建 ", "修改 ", "删除 ", "Create ", "Modify ", "Delete "]
                .iter()
                .find_map(|prefix| line.strip_prefix(prefix))
                .filter(|p| Path::new(p).is_absolute())
                .map(str::to_owned)
        })
        .collect()
}

// Only simple commands are recognized. Quoted documentation, heredocs,
// substitutions and shell control structures cannot become Git push evidence.
fn runs_git_push(summary: &str) -> bool {
    let Some(outer) = shlex::split(summary) else {
        return false;
    };
    let script = if outer.len() == 3
        && matches!(
            Path::new(&outer[0]).file_name().and_then(|s| s.to_str()),
            Some("sh" | "bash" | "zsh")
        )
        && matches!(outer[1].as_str(), "-c" | "-lc")
    {
        outer[2].as_str()
    } else {
        summary
    };
    if shlex::split(script).is_some_and(|words| {
        words.iter().any(|w| {
            matches!(
                w.as_str(),
                "if" | "then" | "fi" | "for" | "while" | "case" | "do" | "done"
            )
        })
    }) {
        return false;
    }
    if script.contains("<<") || script.contains("$(") || script.contains('`') {
        return false;
    }
    let mut normalized = String::new();
    let mut quote = None;
    let mut escaped = false;
    let mut chars = script.chars().peekable();
    while let Some(c) = chars.next() {
        if escaped {
            normalized.push(c);
            escaped = false;
            continue;
        }
        if c == '\\' && quote != Some('\'') {
            normalized.push(c);
            escaped = true;
            continue;
        }
        if let Some(q) = quote {
            normalized.push(c);
            if c == q {
                quote = None;
            }
        } else if c == '\'' || c == '"' {
            quote = Some(c);
            normalized.push(c);
        } else if matches!(c, '(' | ')' | '{' | '}' | '<' | '>') {
            return false;
        } else if matches!(c, ';' | '|' | '&' | '\n') {
            normalized.push(' ');
            normalized.push(if c == '\n' { ';' } else { c });
            if chars.peek() == Some(&c) && matches!(c, '|' | '&') {
                normalized.push(chars.next().unwrap());
            }
            normalized.push(' ');
        } else {
            normalized.push(c);
        }
    }
    let Some(words) = shlex::split(&normalized) else {
        return false;
    };
    for command in words.split(|w| matches!(w.as_str(), ";" | "&&" | "||" | "|")) {
        let Some(first) = command.first() else {
            continue;
        };
        if Path::new(first).file_name().and_then(|s| s.to_str()) != Some("git") {
            continue;
        }
        let mut at = 1;
        while at < command.len()
            && matches!(
                command[at].as_str(),
                "-C" | "-c" | "--git-dir" | "--work-tree"
            )
        {
            at += 2;
        }
        if command.get(at).map(String::as_str) == Some("push")
            && !command[at + 1..]
                .iter()
                .any(|arg| arg == "--dry-run" || arg == "-n")
        {
            return true;
        }
    }
    false
}

fn remote_key(url: &str) -> Option<String> {
    let url = url.trim().trim_end_matches('/').trim_end_matches(".git");
    if url.contains("://") {
        let parsed = reqwest::Url::parse(url).ok()?;
        let host = parsed.host_str()?.to_ascii_lowercase();
        let port = parsed
            .port()
            .filter(|p| !(parsed.scheme() == "ssh" && *p == 22));
        Some(format!(
            "{host}{}{}",
            port.map(|p| format!(":{p}")).unwrap_or_default(),
            parsed.path()
        ))
    } else if let Some((host, path)) = url.split_once(':') {
        Some(format!(
            "{}/{}",
            host.rsplit('@').next()?.to_ascii_lowercase(),
            path
        ))
    } else {
        Some(url.to_string())
    }
}

fn push_receipts(output: &str) -> Vec<Push> {
    let mut remote = None;
    let mut pushes = Vec::new();
    for line in output.lines() {
        if let Some(url) = line.strip_prefix("To ") {
            remote = remote_key(url);
            continue;
        }
        let words: Vec<_> = line.split_whitespace().collect();
        if words.len() != 4 || words[2] != "->" {
            continue;
        }
        let Some((old, new)) = words[0].split_once("..") else {
            continue;
        };
        let valid = |s: &str| {
            (7..=40).contains(&s.len())
                && s.bytes()
                    .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
        };
        if !valid(old) || !valid(new) {
            continue;
        }
        if let Some(remote) = &remote {
            pushes.push(Push {
                remote: remote.clone(),
                old: old.into(),
                new: new.into(),
            });
        }
    }
    pushes
}

impl Journal {
    fn apply(&mut self, event: Event, session: &str) {
        self.sequence = self.sequence.max(event.seq);
        if event.kind == "session_started" {
            self.own = event.session_id.as_deref() == Some(session);
            self.seen_own |= self.own;
            self.pending.clear();
            return;
        }
        if !self.own {
            return;
        }
        let Some(id) = event.call_id else { return };
        if event.kind == "tool_requested" {
            let action = match event.name.as_deref() {
                Some("apply_patch") => Some(Pending::Patch(patch_paths(
                    event.summary.as_deref().unwrap_or(""),
                ))),
                Some("shell") if runs_git_push(event.summary.as_deref().unwrap_or("")) => {
                    Some(Pending::Push(event.cwd))
                }
                _ => None,
            };
            if let Some(action) = action {
                if self.pending.len() < 128 {
                    self.pending.insert(id, action);
                }
            }
        } else if event.kind == "tool_completed" {
            match self.pending.remove(&id) {
                Some(Pending::Patch(paths)) if event.success == Some(true) => {
                    for path in event.changed_files.unwrap_or(paths) {
                        remember(&mut self.paths, event.seq, path);
                    }
                }
                Some(Pending::Push(cwd)) => {
                    // A later command may have failed after push already succeeded.
                    // Only Git's successful fast-forward receipts establish files.
                    for push in push_receipts(event.output.as_deref().unwrap_or("")) {
                        self.receipts.retain(|r| r.push != push);
                        self.receipts.push(Receipt {
                            sequence: event.seq,
                            push,
                            cwd: cwd.clone(),
                        });
                        if self.receipts.len() > MAX_RECEIPTS {
                            self.receipts.remove(0);
                        }
                    }
                }
                _ => {}
            }
        }
    }

    fn poll(&mut self, path: &Path, session: &str) -> Result<bool> {
        let mut file = std::fs::File::open(path)?;
        let meta = file.metadata()?;
        let id = (meta.dev(), meta.ino());
        if self.file_id != Some(id) || meta.len() < self.offset {
            *self = Self {
                file_id: Some(id),
                ..Default::default()
            };
        }
        if self.offset == meta.len() {
            return Ok(true);
        }
        file.seek(SeekFrom::Start(self.offset))?;
        let mut reader = std::io::BufReader::new(file);
        let start = self.offset;
        let mut line = Vec::new();
        while self.offset < meta.len() && self.offset - start < READ_BUDGET {
            line.clear();
            let count = std::io::Read::take(&mut reader, MAX_LINE).read_until(b'\n', &mut line)?;
            if count == 0 || !line.ends_with(b"\n") {
                if count as u64 == MAX_LINE {
                    bail!("session file record exceeds line budget");
                }
                break;
            }
            if self.generation.is_empty() {
                self.generation = texo_proto::paths::snapshot_key(&String::from_utf8_lossy(&line));
            }
            let event: Event =
                serde_json::from_slice(&line).context("invalid session file journal event")?;
            if event.seq <= self.sequence && event.seq != 0 {
                bail!("session file journal sequence regressed");
            }
            self.apply(event, session);
            self.offset += count as u64;
            #[cfg(test)]
            {
                self.bytes_read += count as u64;
            }
        }
        // A partial final line is normal. It cannot invalidate earlier evidence.
        Ok(self.offset == meta.len() || self.offset - start < READ_BUDGET)
    }

    fn cursor(&self) -> FileChangeCursor {
        FileChangeCursor {
            generation: self.generation.clone(),
            sequence: self.sequence,
        }
    }
}

/// Capture the last complete event for an explicit user clear/thread boundary.
/// No conversation content is retained or rewritten.
pub fn cursor(path: &Path) -> Result<FileChangeCursor> {
    let mut journal = Journal::default();
    while !journal.poll(path, "")? {}
    Ok(journal.cursor())
}

#[derive(Clone)]
struct Resolved {
    repo: PathBuf,
    paths: Vec<String>,
}

#[derive(Default)]
pub struct Collector {
    journals: HashMap<String, Journal>,
    origins: HashMap<PathBuf, (Option<std::time::SystemTime>, String)>,
    resolved: HashMap<Push, Resolved>,
    retry_after: HashMap<Push, std::time::Instant>,
    #[cfg(test)]
    directory_scans: usize,
    #[cfg(test)]
    git_calls: usize,
}

pub struct Snapshot {
    pub cursor: FileChangeCursor,
    /// Last successful file evidence, not unrelated conversation events. Web
    /// clear observations advance on retouches without rejecting ordinary chat.
    pub file_cursor: FileChangeCursor,
    pub files: Vec<String>,
    pub seen_own: bool,
}

impl Collector {
    async fn git(&mut self, repo: &Path, args: &[&str]) -> Option<String> {
        #[cfg(test)]
        {
            self.git_calls += 1;
        }
        let args = args.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let (out, _, code, truncated) = crate::git::run(repo, &args).await.ok()?;
        (code == 0 && !truncated).then_some(out)
    }

    async fn origin(&mut self, repo: &Path) -> Option<String> {
        let stamp = repo
            .join(".git/config")
            .metadata()
            .ok()
            .and_then(|m| m.modified().ok());
        if let Some((prior, key)) = self.origins.get(repo) {
            if *prior == stamp && repo.join(".git").exists() {
                return Some(key.clone());
            }
        }
        let key = remote_key(
            self.git(repo, &["remote", "get-url", "origin"])
                .await?
                .trim(),
        )?;
        self.origins.insert(repo.into(), (stamp, key.clone()));
        Some(key)
    }

    async fn resolve(&mut self, receipt: &Receipt, candidates: &[PathBuf]) -> Option<Resolved> {
        if let Some(resolved) = self.resolved.get(&receipt.push) {
            if resolved.repo.join(".git").exists() {
                return Some(resolved.clone());
            }
        }
        let push = &receipt.push;
        for repo in candidates {
            if self.origin(repo).await.as_deref() != Some(push.remote.as_str()) {
                continue;
            }
            // Prefer the checkout containing the published baseline, not a stale
            // copy of that remote or another session's unfinished workspace.
            if self
                .git(repo, &["merge-base", "--is-ancestor", &push.new, "HEAD"])
                .await
                .is_none()
                || self
                    .git(repo, &["merge-base", "--is-ancestor", &push.old, &push.new])
                    .await
                    .is_none()
            {
                continue;
            }
            let range = format!("{}..{}", push.old, push.new);
            let output = self
                .git(
                    repo,
                    &[
                        "log",
                        "--format=",
                        "--raw",
                        "--root",
                        "--no-renames",
                        "-z",
                        &range,
                    ],
                )
                .await?;
            // --raw -z separates metadata from the exact filename, including
            // filenames beginning with a newline. Renames are emitted as D+A.
            let mut fields = output.split('\0');
            let mut paths = Vec::new();
            while let Some(metadata) = fields.next() {
                if !metadata.trim_start_matches('\n').starts_with(':') {
                    continue;
                }
                let Some(path) = fields.next() else { break };
                if path.is_empty()
                    || Path::new(path).is_absolute()
                    || Path::new(path)
                        .components()
                        .any(|c| c == std::path::Component::ParentDir)
                {
                    continue;
                }
                if !paths.iter().any(|p| p == path) {
                    paths.push(path.to_string());
                }
                if paths.len() == texo_proto::model::MAX_TOUCHED {
                    break;
                }
            }
            let resolved = Resolved {
                repo: repo.clone(),
                paths,
            };
            if self.resolved.len() >= 1024 {
                self.resolved.clear();
            }
            self.resolved.insert(push.clone(), resolved.clone());
            return Some(resolved);
        }
        None
    }

    pub async fn collect(&mut self, root: &Path, session: &Session) -> Result<Option<Snapshot>> {
        let path = root
            .join("agents")
            .join(session.id.as_str())
            .join("events.jsonl");
        if !path.is_file() {
            return Ok(None);
        }
        let mut journal = self
            .journals
            .remove(session.id.as_str())
            .unwrap_or_default();
        let id = session.id.as_str().to_string();
        let (journal, result) = tokio::task::spawn_blocking(move || {
            let result = journal.poll(&path, &id);
            (journal, result)
        })
        .await?;
        let caught_up = match result {
            Ok(value) => value,
            Err(error) => {
                self.journals.insert(session.id.as_str().into(), journal);
                return Err(error);
            }
        };
        let current = journal.cursor();
        let file_cursor = FileChangeCursor {
            generation: current.generation.clone(),
            sequence: journal.paths.iter().map(|(seq, _)| *seq)
                .chain(journal.receipts.iter().map(|r| r.sequence)).max().unwrap_or(0),
        };
        let seen_own = journal.seen_own;
        let cutoff = session
            .touched_after
            .as_ref()
            .filter(|c| c.generation == current.generation)
            .map_or(0, |c| c.sequence);
        let mut paths: Vec<_> = journal
            .paths
            .iter()
            .filter(|(seq, _)| *seq > cutoff)
            .cloned()
            .collect();
        let receipts = journal
            .receipts
            .iter()
            .filter(|r| r.sequence > cutoff)
            .cloned()
            .collect::<Vec<_>>();
        // Patch evidence needs no repository discovery. Immutable push receipts
        // already resolved to a live checkout also need no directory walk.
        let now = std::time::Instant::now();
        let mut candidates = Vec::new();
        let needs_discovery = receipts.iter().any(|receipt| {
            !self
                .resolved
                .get(&receipt.push)
                .is_some_and(|r| r.repo.join(".git").exists())
                && !self
                    .retry_after
                    .get(&receipt.push)
                    .is_some_and(|until| now < *until)
        });
        if caught_up && needs_discovery {
            // Source-owned patch directories identify a working copy without scanning
            // unrelated tasks. Published files can later resolve in the original repo.
            let mut bases = Vec::new();
            if let Some(agent) = &session.agent {
                bases.push(agent.cwd.clone());
            }
            if let texo_proto::SessionKind::AgentStream { cwd, .. } = &session.kind {
                bases.push(cwd.clone());
            }
            for (_, path) in &journal.paths {
                if let Some(workspace) = Path::new(path)
                    .ancestors()
                    .find(|p| p.file_name().is_some_and(|n| n == ".work"))
                    .and_then(Path::parent)
                {
                    bases.push(workspace.to_path_buf());
                }
            }
            // Stable workspace checkouts precede disposable task copies.
            let mut seen = HashSet::new();
            let mut seen_bases = HashSet::new();
            for base in bases {
                if !seen_bases.insert(base.clone()) {
                    continue;
                }
                if let Some(repo) = base.ancestors().find(|p| p.join(".git").exists()) {
                    if seen.insert(repo.to_path_buf()) {
                        candidates.push(repo.to_path_buf());
                    }
                }
                #[cfg(test)]
                {
                    self.directory_scans += 1;
                }
                if let Ok(entries) = std::fs::read_dir(&base) {
                    for entry in entries.flatten().take(MAX_REPOS) {
                        let path = entry.path();
                        if path.join(".git").exists() && seen.insert(path.clone()) {
                            candidates.push(path);
                        }
                    }
                }
            }
            for path in journal
                .paths
                .iter()
                .filter_map(|(_, p)| Path::new(p).parent())
                .chain(receipts.iter().filter_map(|r| r.cwd.as_deref()))
            {
                if let Some(repo) = path.ancestors().find(|p| p.join(".git").exists()) {
                    if seen.insert(repo.to_path_buf()) {
                        candidates.push(repo.to_path_buf());
                    }
                }
            }
            candidates.truncate(MAX_REPOS);
        }
        self.journals
            .insert(session.id.as_str().to_string(), journal);
        if !caught_up {
            return Ok(None);
        }
        for receipt in receipts {
            if self
                .retry_after
                .get(&receipt.push)
                .is_some_and(|until| now < *until)
            {
                continue;
            }
            if let Some(resolved) = self.resolve(&receipt, &candidates).await {
                self.retry_after.remove(&receipt.push);
                for relative in resolved.paths {
                    paths.push((
                        receipt.sequence,
                        resolved.repo.join(relative).to_string_lossy().into_owned(),
                    ));
                }
            } else {
                // Missing/lagging checkouts can recover without new journal data.
                // Bound retries rather than rescan every two seconds forever.
                self.retry_after
                    .insert(receipt.push, now + std::time::Duration::from_secs(30));
            }
        }
        paths.sort_by_key(|(sequence, _)| *sequence);
        let mut unique = Vec::new();
        for (sequence, path) in paths {
            remember(&mut unique, sequence, path);
        }
        Ok(Some(Snapshot {
            cursor: current,
            file_cursor,
            files: unique.into_iter().rev().map(|(_, p)| p).collect(),
            seen_own,
        }))
    }

    pub fn retain(&mut self, sessions: &[Session]) {
        let sessions: HashSet<_> = sessions.iter().map(|s| s.id.as_str()).collect();
        self.journals.retain(|id, _| sessions.contains(id.as_str()));
        if !self.retry_after.is_empty() {
            let live: HashSet<_> = self
                .journals
                .values()
                .flat_map(|j| j.receipts.iter().map(|r| &r.push))
                .collect();
            self.retry_after.retain(|push, _| live.contains(push));
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use serde_json::{Value, json};
    use std::io::Write;

    pub fn native(id: &str, cwd: &Path) -> Session {
        serde_json::from_value(json!({
            "id":id, "kind":"agent_stream", "command":["texo","codex-app"], "cwd":cwd,
            "env":[], "login":false, "title":"test", "state":"idle", "liveness":"restorable",
            "created_at":0, "agent":{"tool":"codex", "id":"thread-a", "cwd":cwd}
        }))
        .unwrap()
    }

    pub fn append(path: &Path, events: &[Value]) {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .unwrap();
        for event in events {
            writeln!(file, "{event}").unwrap();
        }
    }

    #[tokio::test]
    async fn patch_only_sessions_do_not_scan_and_appends_still_arrive() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("agents/child/events.jsonl");
        append(
            &path,
            &[
                json!({"seq":1,"type":"session_started","session_id":"child"}),
                json!({"seq":2,"type":"tool_requested","call_id":"p","name":"apply_patch","summary":"修改 /tmp/owned.rs"}),
                json!({"seq":3,"type":"tool_completed","call_id":"p","success":true}),
            ],
        );
        let session = native("child", dir.path());
        let mut collector = Collector::default();
        for _ in 0..30 {
            let value = collector
                .collect(dir.path(), &session)
                .await
                .unwrap()
                .unwrap();
            assert_eq!(value.files, vec!["/tmp/owned.rs"]);
        }
        assert_eq!(collector.directory_scans, 0);
        assert_eq!(collector.git_calls, 0);
        append(
            &path,
            &[
                json!({"seq":4,"type":"tool_requested","call_id":"p2","name":"apply_patch","summary":"修改 /tmp/new.rs"}),
                json!({"seq":5,"type":"tool_completed","call_id":"p2","success":true}),
            ],
        );
        assert!(
            collector
                .collect(dir.path(), &session)
                .await
                .unwrap()
                .unwrap()
                .files
                .contains(&"/tmp/new.rs".into())
        );
    }

    #[tokio::test]
    async fn unavailable_push_discovery_backs_off_but_remains_retryable() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("agents/child/events.jsonl");
        append(
            &path,
            &[
                json!({"seq":1,"type":"session_started","session_id":"child"}),
                json!({"seq":2,"type":"tool_requested","call_id":"p","name":"shell","summary":"git push origin main"}),
                json!({"seq":3,"type":"tool_completed","call_id":"p","success":true,"output":"To git.example.org:usetexo/missing.git\n abcdef12..abcdef34 main -> main"}),
            ],
        );
        let session = native("child", dir.path());
        let mut collector = Collector::default();
        collector.collect(dir.path(), &session).await.unwrap();
        let scans = collector.directory_scans;
        assert_eq!(
            scans, 1,
            "same workspace in agent and session is visited once"
        );
        for _ in 0..30 {
            collector.collect(dir.path(), &session).await.unwrap();
        }
        assert_eq!(collector.directory_scans, scans);
        for until in collector.retry_after.values_mut() {
            *until = std::time::Instant::now();
        }
        collector.collect(dir.path(), &session).await.unwrap();
        assert_eq!(collector.directory_scans, scans + 1);
        collector.retain(&[]);
        assert!(collector.retry_after.is_empty());
    }

    fn git(repo: &Path, args: &[&str]) -> String {
        let output = std::process::Command::new("git")
            .current_dir(repo)
            .args(args)
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "git {args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8(output.stdout)
            .unwrap()
            .trim_end()
            .to_string()
    }

    #[test]
    fn push_must_be_an_executed_command_not_documentation_or_log_output() {
        for command in [
            "git push origin main",
            "git pull --rebase origin main && git push origin main && git status --short",
            "git -C '/path with spaces' push origin main",
            "cd /repo; git push origin main",
        ] {
            assert!(runs_git_push(command), "{command}");
            assert!(runs_git_push(&format!(
                "/bin/zsh -lc {}",
                texo_proto::model::sh_quote(command)
            )));
        }
        for command in [
            "git log",
            "git push --dry-run origin main",
            "git push -n origin main",
            "echo 'git push origin main'",
            "cat <<'EOF'\ngit push\nEOF",
            "python3 -c 'print(\"git push\")'",
            "echo $(git push)",
            "if false; then git push; fi",
        ] {
            assert!(!runs_git_push(command), "{command}");
        }
        let receipt = "To git.example.org:usetexo/repo.git\n abcdef0..bcdef01 main -> main\n";
        assert_eq!(push_receipts(receipt).len(), 1);
        assert_eq!(
            remote_key("ssh://git@git.example.org:22/usetexo/repo.git"),
            remote_key("git@git.example.org:usetexo/repo.git")
        );
        assert!(
            push_receipts(
                "To example.com:r.git\n + abcdef0...bcdef01 main -> main (forced update)"
            )
            .is_empty()
        );
    }

    #[test]
    fn journal_replays_english_and_chinese_patch_summaries_without_changed_files() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.jsonl");
        append(&path, &[
            json!({"seq":1,"type":"session_started","session_id":"child"}),
            json!({"seq":2,"type":"tool_requested","call_id":"patch","name":"apply_patch",
                "summary":"Create /repo/new.rs\nModify /repo/edit.rs\nDelete /repo/gone.rs\n新建 /repo/old-new.rs\n修改 /repo/old-edit.rs\n删除 /repo/old-gone.rs\nModify relative.rs"}),
            json!({"seq":3,"type":"tool_completed","call_id":"patch","success":true}),
        ]);
        let mut journal = Journal::default();
        journal.poll(&path, "child").unwrap();
        let paths: Vec<&str> = journal.paths.iter().map(|(_, path)| path.as_str()).collect();
        assert_eq!(paths, ["/repo/new.rs", "/repo/edit.rs", "/repo/gone.rs",
            "/repo/old-new.rs", "/repo/old-edit.rs", "/repo/old-gone.rs"]);
    }

    #[test]
    fn legacy_journal_restores_successful_own_patches_and_reads_only_appended_complete_events() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.jsonl");
        append(
            &path,
            &[
                json!({"seq":1,"type":"session_started","session_id":"parent"}),
                json!({"seq":2,"type":"tool_requested","call_id":"parent","name":"apply_patch","summary":"修改 /repo/parent.rs"}),
                json!({"seq":3,"type":"tool_completed","call_id":"parent","success":true}),
                json!({"seq":4,"type":"session_started","session_id":"child"}),
                json!({"seq":5,"type":"tool_requested","call_id":"own","name":"apply_patch","summary":"修改 /repo/own.rs"}),
                json!({"seq":6,"type":"tool_completed","call_id":"own","success":true}),
                json!({"seq":7,"type":"tool_requested","call_id":"bad","name":"apply_patch","summary":"修改 /repo/rejected.rs"}),
                json!({"seq":8,"type":"tool_completed","call_id":"bad","success":false}),
                json!({"seq":9,"type":"tool_requested","call_id":"read","name":"shell","summary":"git log"}),
                json!({"seq":10,"type":"tool_completed","call_id":"read","success":true,"output":"To git.example.org:p/r.git\n abcdef0..bcdef01 main -> main"}),
            ],
        );
        let mut journal = Journal::default();
        assert!(journal.poll(&path, "child").unwrap());
        assert_eq!(journal.paths, [(6, "/repo/own.rs".into())]);
        assert!(journal.receipts.is_empty());
        let read = journal.bytes_read;
        journal.poll(&path, "child").unwrap();
        assert_eq!(
            journal.bytes_read, read,
            "idle polls must not reparse history"
        );
        let partial = r#"{"seq":11,"type":"tool_requested","call_id":"rename","name":"apply_patch","summary":"修改 /repo/old.rs"}"#;
        std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(partial.as_bytes())
            .unwrap();
        journal.poll(&path, "child").unwrap();
        assert_eq!(journal.sequence, 10);
        std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(b"\n")
            .unwrap();
        append(
            &path,
            &[
                json!({"seq":12,"type":"tool_completed","call_id":"rename","success":true,
            "changed_files":["/repo/old.rs","/repo/new.rs"]}),
            ],
        );
        journal.poll(&path, "child").unwrap();
        assert_eq!(journal.paths.len(), 3);
        assert_eq!(journal.paths.last().unwrap().1, "/repo/new.rs");
        assert_eq!(cursor(&path).unwrap(), journal.cursor());
    }

    #[tokio::test]
    async fn successful_push_recovers_exact_committed_files_after_task_copy_cleanup() {
        let dir = tempfile::tempdir().unwrap();
        let workspace = dir.path().join("workspace");
        let repo = workspace.join("project");
        std::fs::create_dir_all(&repo).unwrap();
        git(&repo, &["init", "-q"]);
        git(&repo, &["config", "user.email", "test@example.com"]);
        git(&repo, &["config", "user.name", "Test"]);
        git(
            &repo,
            &[
                "remote",
                "add",
                "origin",
                "git@git.example.org:usetexo/test.git",
            ],
        );
        std::fs::write(repo.join("README.md"), "base\n").unwrap();
        git(&repo, &["add", "."]);
        git(&repo, &["commit", "-qm", "base"]);
        let old = git(&repo, &["rev-parse", "HEAD"]);
        std::fs::write(repo.join("README.md"), "own change\n").unwrap();
        std::fs::write(repo.join("\nodd name.rs"), "exact filename\n").unwrap();
        git(&repo, &["add", "."]);
        git(&repo, &["commit", "-qm", "own"]);
        let new = git(&repo, &["rev-parse", "HEAD"]);
        std::fs::write(repo.join("theirs.rs"), "another session\n").unwrap();
        git(&repo, &["add", "."]);
        git(&repo, &["commit", "-qm", "theirs"]);
        let other = workspace.join("other");
        std::fs::create_dir(&other).unwrap();
        git(&other, &["init", "-q"]);
        git(
            &other,
            &[
                "remote",
                "add",
                "origin",
                "git@git.example.org:usetexo/other.git",
            ],
        );
        std::fs::write(other.join("README.md"), "other repo\n").unwrap();
        let gone = workspace.join(".work/done/project/README.md");
        let path = dir.path().join("agents/child/events.jsonl");
        append(
            &path,
            &[
                json!({"seq":1,"type":"session_started","session_id":"child"}),
                json!({"seq":2,"type":"tool_requested","call_id":"patch","name":"apply_patch","summary":format!("修改 {}",gone.display())}),
                json!({"seq":3,"type":"tool_completed","call_id":"patch","success":true}),
                json!({"seq":4,"type":"tool_requested","call_id":"push","name":"shell","summary":"/bin/zsh -lc 'git push origin main'"}),
                json!({"seq":5,"type":"tool_completed","call_id":"push","success":true,
                "output":format!("To git.example.org:usetexo/test.git\n {}..{} main -> main", &old[..8], &new[..8])}),
            ],
        );
        let session = native("child", &workspace);
        let mut collector = Collector::default();
        let snapshot = collector
            .collect(dir.path(), &session)
            .await
            .unwrap()
            .unwrap();
        assert!(snapshot.seen_own);
        assert!(
            snapshot
                .files
                .contains(&repo.join("README.md").to_string_lossy().into_owned())
        );
        assert!(
            snapshot
                .files
                .contains(&repo.join("\nodd name.rs").to_string_lossy().into_owned())
        );
        assert!(
            !snapshot
                .files
                .iter()
                .any(|p| p.ends_with("theirs.rs") || p.starts_with(other.to_str().unwrap()))
        );
        let diff = git(&repo, &["diff", &old, &new, "--", "README.md"]);
        assert!(
            diff.contains("+own change"),
            "recovered committed row must have a real diff"
        );
        let calls = collector.git_calls;
        let scans = collector.directory_scans;
        for _ in 0..30 {
            collector.collect(dir.path(), &session).await.unwrap();
        }
        assert_eq!(
            collector.directory_scans, scans,
            "resolved receipts must not walk the workspace again"
        );
        assert_eq!(
            collector.git_calls, calls,
            "idle polls must not repeat Git queries"
        );
        let mut cleared = session;
        cleared.touched_after = Some(snapshot.cursor);
        assert!(
            collector
                .collect(dir.path(), &cleared)
                .await
                .unwrap()
                .unwrap()
                .files
                .is_empty()
        );
        let mut restarted = Collector::default();
        assert!(
            restarted
                .collect(dir.path(), &cleared)
                .await
                .unwrap()
                .unwrap()
                .files
                .is_empty()
        );
    }
}
