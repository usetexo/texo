use super::viewport::Viewport;
use anyhow::{Result, ensure};
use serde_json::Value;
use std::{
    collections::HashMap,
    io::Read,
    path::Path,
    process::{Command, Stdio},
};

#[derive(Default)]
pub struct Tools {
    calls: HashMap<String, (usize, String)>,
}
impl Tools {
    pub fn event(&mut self, e: &Value, v: &mut Viewport) -> bool {
        let state = match e["type"].as_str() {
            Some("tool_requested") => "requested",
            Some("tool_started") => "running",
            Some("tool_completed") if e["success"] == true => "succeeded",
            Some("tool_completed" | "tool_failed" | "tool_denied") => "failed",
            _ => return false,
        };
        let Some(id) = e["call_id"].as_str() else {
            return false;
        };
        let (row, summary) = self
            .calls
            .entry(id.into())
            .or_insert_with(|| (v.push(""), String::new()));
        if let Some(s) = e["summary"].as_str() {
            *summary = s.chars().take(512).collect();
        }
        let output = e["output"].as_str().unwrap_or("");
        let mut attribution = String::new();
        if state == "succeeded"
            && matches!(e["name"].as_str(), Some("edit_file" | "write_file" | "replace_file"))
            && let Ok(result) = serde_json::from_str::<Value>(output)
            && result["ok"] == true
            && let Some(path) = result["path"].as_str()
        {
            attribution = format!(" · 本调用修改 {path}");
        }
        let mut clipped: String = output.chars().take(2048).collect();
        if clipped.len() < output.len() {
            clipped.push_str(" … [truncated]");
        }
        v.replace(
            *row,
            &format!(
                "{} · {} {id} · {state} {summary}{attribution}\n{clipped}",
                e["type"].as_str().unwrap(),
                e["name"].as_str().unwrap_or("")
            ),
        );
        true
    }
}

// Closing the pipe before wait also bounds work on very large patches.
fn git_prefix(cwd: &Path, args: &[&str], limit: usize) -> Result<(String, bool)> {
    let mut child = Command::new("git")
        .current_dir(cwd)
        .args(["--no-pager", "-c", "core.quotePath=false"])
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut bytes = Vec::new();
    child
        .stdout
        .take()
        .unwrap()
        .take((limit + 1) as u64)
        .read_to_end(&mut bytes)?;
    let status = child.wait()?;
    let truncated = bytes.len() > limit;
    ensure!(
        truncated || status.success(),
        "Git {} failed ({status})",
        args[0]
    );
    bytes.truncate(limit);
    Ok((String::from_utf8_lossy(&bytes).into_owned(), truncated))
}

pub fn diff(cwd: &Path) -> Result<String> {
    let (root, _) = git_prefix(cwd, &["rev-parse", "--show-toplevel"], 8192)?;
    let root = Path::new(root.trim_end_matches('\n'));
    let (label, base) = match git_prefix(root, &["rev-parse", "--verify", "HEAD"], 128) {
        Ok((rev, _)) => ("HEAD", rev),
        Err(_) => (
            "empty tree",
            git_prefix(root, &["hash-object", "-t", "tree", "--stdin"], 128)?.0,
        ),
    };
    let base = base.trim();
    let (patch, truncated) = git_prefix(
        root,
        &[
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--no-color",
            base,
            "--",
        ],
        65536,
    )?;
    let (paths, path_limit) =
        git_prefix(root, &["ls-files", "--others", "--exclude-standard"], 8192)?;
    let mut text = format!(
        "Repository Diff · {label} {base}\n{} · {}\n{}",
        root.display(),
        if truncated {
            "patch truncated at 64 KiB"
        } else {
            "complete patch"
        },
        patch
    );
    if !paths.is_empty() {
        text.push_str("\nUntracked paths\n");
        text.push_str(&paths);
    }
    if path_limit {
        text.push_str("\n[path list truncated at 8 KiB]");
    }
    if patch.is_empty() && paths.is_empty() {
        text.push_str("Clean");
    }
    Ok(text)
}
