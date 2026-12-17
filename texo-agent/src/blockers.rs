//! Deterministic checkpoint failures are shared with this session's workers.
//! A blocker concerns one file, not the whole workspace, and expires when its cause disappears.
use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};

#[derive(Debug)]
pub struct Hardlink(pub PathBuf);
impl std::fmt::Display for Hardlink {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "Cannot safely checkpoint hard-linked file {}",
            self.0.display()
        )
    }
}
impl std::error::Error for Hardlink {}

#[derive(Serialize, Deserialize)]
struct Block {
    root: PathBuf,
    path: PathBuf,
}
fn directory(session: &Path) -> PathBuf {
    crate::jobs::root(session).join("runtime-blockers")
}
fn record(dir: &Path, path: &Path) -> PathBuf {
    dir.join(format!(
        "hardlink-{:x}.json",
        Sha256::digest(path.as_os_str().as_encoded_bytes())
    ))
}
fn still_blocked(block: &Block) -> bool {
    std::fs::symlink_metadata(&block.path).is_ok_and(|m| m.is_file() && m.nlink() > 1)
}
fn result(path: &Path, cached: bool) -> Value {
    json!({"ok":false,"error":Hardlink(path.into()).to_string(),
        "error_code":"checkpoint_hardlink","retryable":false,"path":path,
        "scope":"target_file","cached":cached,
        "message":"This file's checkpoint is blocked until its hard-link condition changes. Do not retry via another command or worker. Read-only tools and unrelated file edits remain available; report the blocker and existing results."})
}
pub fn failure(error: &anyhow::Error, session: &Path, root: &Path) -> Result<Value> {
    if let Some(unavailable) = error.downcast_ref::<crate::permissions::ReviewUnavailable>() {
        return Ok(json!({"ok":false,"error_code":unavailable.code(),
            "retryable":true,"executed":false,"no_verdict":true,
            "cause":unavailable.to_string(),
            "error":"This action did not run: automatic review was temporarily unavailable without a verdict. This is not a safety denial or authorization. Continue independent authorized work, or propose a still-needed action again for a complete new review. Timeout, output truncation and transient outage share one recovery in this user turn; another unavailable review falls back to user approval. Do not bypass review or claim this action executed."}));
    }
    if error.is::<crate::permissions::ContextOverflow>() {
        return Ok(json!({"ok":false,"error_code":"approval_context_overflow",
            "retryable":true,"executed":false,"no_verdict":true,
            "error":"This action was not reviewed and did not run: automatic review exceeded its context budget. The runtime will try to compact the conversation before the next model request. If the action is still needed afterward, propose it again for a new review. This is not a safety denial or permission to bypass review."}));
    }
    let Some(Hardlink(path)) = error.downcast_ref::<Hardlink>() else {
        return Ok(json!({"ok":false,"error":format!("{error:#}")}));
    };
    let dir = directory(session);
    crate::workspace::private_dir(&dir)?;
    crate::workspace::save(
        &record(&dir, path),
        &Block {
            root: root.into(),
            path: path.clone(),
        },
    )?;
    Ok(result(path, false))
}
pub fn cached(session: &Path, root: &Path, call: &crate::protocol::Call) -> Result<Option<Value>> {
    if !crate::tools::is_edit(&call.name) {
        return Ok(None);
    }
    let Some(path) = call.arguments["path"].as_str() else {
        return Ok(None);
    };
    let Ok(path) = crate::tools::resolve(root, path, call.name == "write_file") else {
        return Ok(None);
    };
    let record = record(&directory(session), &path);
    let block: Block = match std::fs::read(&record) {
        Ok(bytes) => serde_json::from_slice(&bytes).context("Invalid runtime blocker")?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e.into()),
    };
    if block.root != root || block.path != path {
        return Ok(None);
    }
    if still_blocked(&block) {
        return Ok(Some(result(&path, true)));
    }
    // Only runtime-owned records are removed. The workspace file is never changed.
    match std::fs::remove_file(record) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    Ok(None)
}
pub fn active(session: &Path, root: &Path) -> Result<Vec<Value>> {
    let entries = match std::fs::read_dir(directory(session)) {
        Ok(entries) => entries,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(vec![]),
        Err(e) => return Err(e.into()),
    };
    let mut blocks = vec![];
    for entry in entries {
        let entry = entry?;
        // Atomic writers use temporary files in this directory. Readers must never
        // mistake an incomplete temporary file for a published blocker record.
        let name = entry.file_name();
        if !name.to_str().is_some_and(|name| {
            name.starts_with("hardlink-")
                && name.ends_with(".json")
                && name.len() == 78
                && name[9..73].bytes().all(|b| b.is_ascii_hexdigit())
        }) {
            continue;
        }
        if !entry.file_type()?.is_file() {
            continue;
        }
        let bytes = match std::fs::read(entry.path()) {
            Ok(bytes) => bytes,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error.into()),
        };
        let block: Block = serde_json::from_slice(&bytes)?;
        if block.root == root && block.path.starts_with(root) && still_blocked(&block) {
            blocks.push(result(&block.path, true));
        }
    }
    blocks.sort_by_key(|block| block["path"].as_str().unwrap_or_default().to_owned());
    Ok(blocks)
}
