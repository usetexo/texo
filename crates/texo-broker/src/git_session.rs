//! Read-only, session-authorized Git UI. No caller-controlled command or fs root.
use std::{collections::{BTreeMap, HashMap}, path::{Path, PathBuf}};
use anyhow::{Context, Result, ensure, bail};
use texo_proto::{Session, SessionKind, broker::SessionGitAction};
use serde::{Serialize, Deserialize};
use serde_json::{Value, json};
use tokio::io::AsyncReadExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::io::Read;

const LIMIT: usize = 1024 * 1024; // Leaves room for JSON escaping in the 4MiB transport.
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Change {
    path: String, absolute: String, repo: Option<String>, status: String,
    old_path: Option<String>, added: Option<u64>, removed: Option<u64>,
}
pub fn directory(s: &Session) -> Result<String> {
    let p = match &s.kind {
        SessionKind::Terminal { cwd, .. } | SessionKind::AgentStream { cwd, .. } => cwd,
        SessionKind::File { path } => path,
        _ => bail!("This session has no file directory"),
    };
    Ok(p.to_string_lossy().into_owned())
}
pub fn verify(s: &Session, cwd: &str, created: u64) -> Result<()> {
    ensure!(!s.archived && s.created_at == created && directory(s)? == cwd, "Original session source changed; refresh");
    Ok(())
}
pub fn agent(s: &Session) -> bool {
    matches!(s.kind, SessionKind::AgentStream { .. }) || s.agent.is_some() || s.terminal_agent_brand().is_some()
}
async fn git(cwd: &Path, args: &[&str], codes: &[i32]) -> Result<String> {
    let mut command=tokio::process::Command::new("git");
    command.args(["-c","core.quotepath=false","-c","core.fsmonitor=false","-c","diff.external="])
        .args(args).current_dir(cwd).env("GIT_PAGER","cat").env("GIT_OPTIONAL_LOCKS","0")
        .env("GIT_TERMINAL_PROMPT","0").env("LC_ALL","C").env("NO_COLOR","1")
        .stdout(std::process::Stdio::piped()).stderr(std::process::Stdio::piped()).kill_on_drop(true);
    let mut child=command.spawn().context("Cannot start Git; check the directory and permissions on the source machine")?;
    let stdout=child.stdout.take().context("Git output is unavailable")?;
    let stderr=child.stderr.take().context("Git diagnostics are unavailable")?;
    let result=tokio::time::timeout(std::time::Duration::from_secs(15), async {
        let out=async {let mut data=Vec::new();stdout.take((LIMIT+1) as u64).read_to_end(&mut data).await?;Ok::<_,std::io::Error>(data)};
        let err=async {let mut data=Vec::new();stderr.take(4097).read_to_end(&mut data).await?;Ok::<_,std::io::Error>(data)};
        let (out,err)=tokio::try_join!(out,err)?;
        ensure!(out.len()<=LIMIT,"Diff or change list exceeds 1 MiB; view the complete content in an editor on the source machine");
        let code=child.wait().await?.code().unwrap_or(-1);
        Ok::<_,anyhow::Error>((String::from_utf8(out).context("Git output is not UTF-8; cannot safely identify files")?,String::from_utf8_lossy(&err).into_owned(),code))
    }).await.context("Git query exceeded 15 seconds; read stopped")?;
    if result.is_err(){let _=child.kill().await;let _=child.wait().await;}
    let (text,err,code)=result?;
    ensure!(codes.contains(&code), "Git query failed ({code}): {}", err.chars().take(1024).collect::<String>());
    Ok(text)
}
async fn root(dir: &Path) -> Result<Option<String>> {
    std::fs::metadata(dir).context("Original directory is missing or inaccessible")?;
    let (_, err, code, _) = crate::git::run(dir, &["rev-parse".into(), "--is-inside-work-tree".into()]).await?;
    if code != 0 {
        // Do not turn a permission/corrupt-index/safe.directory failure into a clean repository.
        ensure!(err.contains("not a git repository"), "Cannot locate repository: {}", err.chars().take(1024).collect::<String>());
        return Ok(None);
    }
    Ok(Some(git(dir, &["rev-parse", "--show-toplevel"], &[0]).await?.trim_end_matches('\n').to_string()))
}
fn status(raw: &str, repo: &str) -> Result<Vec<Change>> {
    let mut fields = raw.split('\0').filter(|s| !s.is_empty());
    let mut result = Vec::new();
    while let Some(field) = fields.next() {
        ensure!(field.len() > 3 && field.as_bytes()[2] == b' ', "Incomplete Git status format");
        let code = &field[..2]; let path = &field[3..];
        ensure!(!Path::new(path).is_absolute() && !Path::new(path).components().any(|p| matches!(p, std::path::Component::ParentDir)), "Git returned an invalid path");
        let renamed = code.contains('R') || code.contains('C');
        let old = if renamed { Some(fields.next().context("Incomplete rename source")?.to_string()) } else { None };
        let symbol = if code == "??" { "?" } else if renamed { "R" } else {
            match code.chars().rev().find(|c| *c != ' ').unwrap_or('M') { 'A' => "A", 'D' => "D", _ => "M" }
        };
        result.push(Change { path: path.into(), absolute: Path::new(repo).join(path).to_string_lossy().into_owned(), repo: Some(repo.into()), status: symbol.into(), old_path: old, added: None, removed: None });
    }
    Ok(result)
}
// --numstat -z: rename records have an empty path followed by OLD\0NEW\0.
fn counts(raw: &str) -> HashMap<String, (Option<u64>, Option<u64>)> {
    let mut out: HashMap<String, (Option<u64>, Option<u64>)> = HashMap::new();
    let mut parts = raw.split('\0');
    while let Some(part) = parts.next() {
        let mut cols = part.trim_start_matches('\n').splitn(3, '\t');
        let (Some(a), Some(r), Some(p)) = (cols.next(), cols.next(), cols.next()) else { continue };
        let path = if p.is_empty() { let _ = parts.next(); parts.next().unwrap_or("") } else { p };
        if path.is_empty() { continue }
        let value = (a.parse::<u64>().ok(), r.parse::<u64>().ok());
        out.entry(path.into()).and_modify(|v| { v.0 = v.0.zip(value.0).map(|(a,b)| a+b); v.1 = v.1.zip(value.1).map(|(a,b)| a+b); }).or_insert(value);
    }
    out
}
async fn repo_changes(repo: &str) -> Result<Vec<Change>> {
    let cwd = Path::new(repo);
    let mut files = status(&git(cwd, &["status", "--porcelain=v1", "-z", "--untracked-files=all"], &[0]).await?, repo)?;
    if files.is_empty() { return Ok(files) }
    let (_, _, code, _) = crate::git::run(cwd, &["rev-parse".into(), "--verify".into(), "HEAD".into()]).await?;
    let raw = if code == 0 { git(cwd, &["diff", "--no-ext-diff", "--no-textconv", "HEAD", "--numstat", "-z"], &[0]).await? }
        else { git(cwd, &["diff", "--no-ext-diff", "--no-textconv", "--cached", "--numstat", "-z"], &[0]).await? };
    let totals = counts(&raw);
    for file in &mut files { if let Some((a,r)) = totals.get(&file.path) { file.added = *a; file.removed = *r; } }
    Ok(files)
}
async fn list(s: &Session) -> Result<Vec<Change>> {
    let directory = directory(s)?;
    let mut cwd = PathBuf::from(&directory);
    // File sessions may carry a location suffix; a real colon filename wins.
    if matches!(s.kind, SessionKind::File { .. }) {
        if !cwd.try_exists()? {
            // Same location suffix convention as Files.resolveOpen. A literal
            // filename always wins; a vanished directory never becomes its parent.
            for marker in ["#L", ":"] {
                if let Some((base,line))=directory.rsplit_once(marker) {
                    if !line.is_empty() && line.bytes().all(|b|b.is_ascii_digit()) && Path::new(base).try_exists()? {cwd=base.into();break;}
                }
            }
        }
        let info=std::fs::metadata(&cwd).context("Original file or directory is missing; refresh the source session")?;
        if !info.is_dir(){cwd=cwd.parent().context("File has no directory")?.into();}
    }
    if !agent(s) {
        return match root(&cwd).await? { Some(repo) => repo_changes(&repo).await, None => Ok(vec![]) };
    }
    let mut dirs: BTreeMap<PathBuf, Option<String>> = BTreeMap::new();
    let mut normalized=HashMap::new();
    let mut canonical_dirs:HashMap<PathBuf,PathBuf>=HashMap::new();
    for p in &s.touched {
        ensure!(Path::new(p).is_absolute(), "File source is not an absolute path");
        let dir = Path::new(p).parent().context("File has no directory")?.to_path_buf();
        if dirs.contains_key(&dir) {
            let canonical=canonical_dirs[&dir].join(Path::new(p).file_name().context("Invalid filename")?);
            normalized.insert(p.clone(),canonical);continue;
        }
        let mut existing = dir.clone();
        let mut suffix=Vec::new();
        while !existing.try_exists()? && existing.parent().is_some() {suffix.push(existing.file_name().context("Invalid directory name")?.to_os_string());existing = existing.parent().unwrap().into(); }
        let mut canonical=existing.canonicalize()?;for part in suffix.iter().rev(){canonical.push(part);}canonical_dirs.insert(dir.clone(),canonical.clone());canonical.push(Path::new(p).file_name().context("Invalid filename")?);
        normalized.insert(p.clone(),canonical);
        dirs.insert(dir, root(&existing).await?);
    }
    let mut repositories = BTreeMap::new();
    let mut histories = BTreeMap::new();
    for repo in dirs.values().flatten() {
        if repositories.contains_key(repo) { continue }
        let files = repo_changes(repo).await?;
        let needs_history = s.touched.iter().any(|p| normalized[p].starts_with(repo) && !files.iter().any(|f| Path::new(&f.absolute)==normalized[p]));
        let mut totals = HashMap::new();
        if needs_history {
            let (_, _, code, _) = crate::git::run(Path::new(repo), &["rev-parse".into(), "--verify".into(), "HEAD".into()]).await?;
            if code == 0 { totals = counts(&git(Path::new(repo), &["log", &format!("--since=@{} +0000", s.created_at/1000), "--numstat", "-z", "--no-renames", "--no-color", "--format=", "HEAD"], &[0]).await?); }
        }
        histories.insert(repo.clone(), totals); repositories.insert(repo.clone(), files);
    }
    let mut out = Vec::new();
    for absolute in &s.touched {
        let dir = Path::new(absolute).parent().unwrap();
        let repo = dirs.get(dir).cloned().flatten();
        let existing = repo.as_ref().and_then(|r| repositories.get(r)).and_then(|fs| fs.iter().find(|f| Path::new(&f.absolute)==normalized[absolute]));
        if let Some(file) = existing {let mut file=file.clone();file.absolute=absolute.clone();out.push(file); continue }
        if !dir.try_exists()? { continue } // Entire retired task copy disappeared; retain broker record.
        let relative = repo.as_ref().and_then(|r| normalized[absolute].strip_prefix(r).ok()).map(|p| p.to_string_lossy().into_owned());
        let totals = repo.as_ref().and_then(|r| histories.get(r)).and_then(|h| relative.as_ref().and_then(|p| h.get(p)));
        out.push(Change { path: relative.unwrap_or_else(|| absolute.clone()), absolute: absolute.clone(), repo: repo.clone(), status: if totals.is_some() { "✓" } else if repo.is_some() { "·" } else { "unmanaged" }.into(), old_path: None, added: totals.and_then(|v| v.0), removed: totals.and_then(|v| v.1) });
    }
    Ok(out)
}
async fn patch(file: &Change, context: u32) -> Result<Value> {
    ensure!([3,25,200,100000].contains(&context), "Invalid context range");
    let target = Path::new(&file.absolute);
    // Symlinks and submodule directories are valid Git objects. Only the
    // neutral whole-file fallback may open a regular file descriptor.
    let metadata = match std::fs::symlink_metadata(target) { Ok(m) => Some(m), Err(e) if e.kind() == std::io::ErrorKind::NotFound => None, Err(e) => return Err(e.into()) };
    if let Some(m) = &metadata { ensure!(m.file_type().is_symlink() || m.is_file() || m.is_dir(), "Target is not a viewable Git file"); }
    let cwd = Path::new(file.repo.as_deref().unwrap_or("/"));
    let ctx = format!("--unified={context}");
    let base = ["diff", "--no-ext-diff", "--no-textconv", "--no-color", "--patch", &ctx];
    let mut source = "git";
    let mut text = String::new();
    if source == "git" && file.repo.is_some() {
        let literal = format!(":(top,literal){}", file.path);
        if file.status == "?" {
            text = git(cwd, &[base.to_vec(), vec!["--no-index", "--", "/dev/null", &file.absolute]].concat(), &[0,1]).await?;
        } else {
            let (_, _, code, _) = crate::git::run(cwd, &["rev-parse".into(), "--verify".into(), "HEAD".into()]).await?;
            let old_literal=file.old_path.as_ref().map(|p|format!(":(top,literal){p}"));
            let mut args=[base.to_vec(), if code == 0 { vec!["HEAD", "--", &literal] } else { vec!["--cached", "--", &literal] }].concat();
            if let Some(old)=&old_literal{args.push(old);}
            text = git(cwd, &args, &[0]).await?;
            if text.is_empty() && code == 0 { text = git(cwd, &["log", "-1", "--patch", "--no-ext-diff", "--no-textconv", "--no-color", &ctx, "--", &literal], &[0]).await?; }
        }
    }
    let mut whole = None;
    if !text.contains("@@ ") && !text.contains("Binary files ") && metadata.is_some() {
        ensure!(metadata.as_ref().unwrap().is_file(), "This Git object has no file content; view it on the source machine or copy its path");
        ensure!(metadata.as_ref().unwrap().len() <= LIMIT as u64, "File exceeds 1 MiB; view the complete content in an editor on the source machine");
        let mut handle=std::fs::OpenOptions::new().read(true).custom_flags(rustix::fs::OFlags::NOFOLLOW.bits() as i32|rustix::fs::OFlags::NONBLOCK.bits() as i32).open(target)?;
        let opened=handle.metadata()?;
        ensure!(opened.is_file()&&opened.ino()==metadata.as_ref().unwrap().ino()&&opened.dev()==metadata.as_ref().unwrap().dev(),"File changed; refresh the preview");
        let mut data=Vec::new();Read::by_ref(&mut handle).take((LIMIT+1) as u64).read_to_end(&mut data)?;
        ensure!(data.len() <= LIMIT, "File grew during reading; refresh");
        if data.contains(&0) { return Ok(json!({"file":file,"source":source,"binary":true,"text":"","context":context})); }
        whole = Some(String::from_utf8(data).context("File is not UTF-8 text; view it on the source machine")?); source = "wholeFile";
    }
    let after=std::fs::symlink_metadata(target).ok();
    ensure!(metadata.as_ref().map(|m|(m.dev(),m.ino(),m.len(),m.mtime(),m.mtime_nsec(),m.ctime(),m.ctime_nsec()))==after.as_ref().map(|m|(m.dev(),m.ino(),m.len(),m.mtime(),m.mtime_nsec(),m.ctime(),m.ctime_nsec())),"File changed during reading; refresh");
    Ok(json!({"file":file,"source":source,"text":text,"whole":whole,"context":context,"missing":metadata.is_none()}))
}
pub async fn inspect(s: &Session, action: SessionGitAction) -> Result<Value> {
    let files = list(s).await?;
    match action {
        SessionGitAction::List => Ok(json!({"files":files,"agent":agent(s),"touchedPaths":s.touched})),
        SessionGitAction::Diff { path, context } => {
            let file = files.iter().find(|f| f.absolute == path).context("Change no longer belongs to the original session; refresh the list")?;
            patch(file, context).await
        }
        SessionGitAction::Clear { .. } => bail!("Clearing records requires a session transaction"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn agent_diff_uses_git_and_ignores_legacy_file_snapshots() {
        let dir = tempfile::tempdir().unwrap();
        let repo = dir.path().join("repo");
        std::fs::create_dir(&repo).unwrap();
        git(&repo, &["init", "-q"], &[0]).await.unwrap();
        let file_path = repo.join("a.txt");
        std::fs::write(&file_path, "git baseline\n").unwrap();
        git(&repo, &["add", "a.txt"], &[0]).await.unwrap();
        git(&repo, &["-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "baseline"], &[0]).await.unwrap();
        std::fs::write(&file_path, "agent change\n").unwrap();
        let absolute = file_path.to_string_lossy().into_owned();
        let home = dir.path().join("home");
        let legacy = home.join("snapshots/a3f9k2");
        std::fs::create_dir_all(&legacy).unwrap();
        let key = texo_proto::paths::snapshot_key(&absolute);
        std::fs::write(legacy.join(format!("{key}.path")), &absolute).unwrap();
        std::fs::write(legacy.join(&key), "legacy snapshot\n").unwrap();
        let file = Change {path:"a.txt".into(), absolute, repo:Some(repo.to_string_lossy().into_owned()),
            status:"M".into(), old_path:None, added:None, removed:None};
        let result = patch(&file, 3).await.unwrap();
        assert_eq!(result["source"], "git");
        assert!(result["text"].as_str().unwrap().contains("-git baseline"));
        assert!(!result["text"].as_str().unwrap().contains("legacy snapshot"));
        assert_eq!(std::fs::read_to_string(legacy.join(key)).unwrap(), "legacy snapshot\n");
    }

    #[tokio::test]
    async fn a_non_git_file_is_shown_as_current_content_without_a_checkpoint() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("a.txt");
        std::fs::write(&path, "agent output\n").unwrap();
        let file = Change {path:path.to_string_lossy().into_owned(), absolute:path.to_string_lossy().into_owned(),
            repo:None, status:"unmanaged".into(), old_path:None, added:None, removed:None};
        let result = patch(&file, 3).await.unwrap();
        assert_eq!(result["source"], "wholeFile");
        assert_eq!(result["whole"], "agent output\n");
        assert_eq!(result["text"], "");
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1, "只读差异查询不创建备份");
    }

    #[test]
    fn native_agent_attribution_uses_launch_and_foreground_without_running_a_model() {
        for (command, foreground, expected) in [
            (vec!["/own/texo", "grok-tui"], None, true),
            (vec!["/own/texo", "remote"], None, false),
            (vec!["/own/codex"], Some("vim"), true),
            (vec!["/bin/zsh"], Some("claude"), true),
            (vec!["/bin/zsh"], Some("vim"), false),
        ] {
            let session:Session=serde_json::from_value(json!({"id":"a3f9k2","kind":"terminal",
                "command":command,"cwd":"/own","title":"own fixture","created_at":1,
                "state":"idle","liveness":"restorable","foreground":foreground})).unwrap();
            assert_eq!(agent(&session),expected,"{:?}",session.kind);
        }
    }
}
