//! Codex per-process metadata hooks and read-only conversation titles.
//! Hook execution and trust remain under Codex control.
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use anyhow::{Context, Result};
use serde::Deserialize;

pub(super) const HOOK_EVENTS: &[&str] = &[
    "SessionStart",
    "UserPromptSubmit",
    "PostToolUse",
    "Stop",
    "SessionEnd",
];

const HOOK_TIMEOUT: i64 = 5;
const SESSION_END_HOOK_TIMEOUT: i64 = 3;

pub(super) fn hook_timeout(event: &str) -> i64 {
    if event == "SessionEnd" {
        SESSION_END_HOOK_TIMEOUT
    } else {
        HOOK_TIMEOUT
    }
}

fn home() -> PathBuf {
    std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

fn session_index_path() -> PathBuf {
    codex_home().join("session_index.jsonl")
}

fn history_path() -> PathBuf {
    codex_home().join("history.jsonl")
}

fn codex_home() -> PathBuf {
    match std::env::var_os("CODEX_HOME") {
        Some(dir) if !dir.is_empty() => PathBuf::from(dir),
        _ => home().join(".codex"),
    }
}

#[derive(Deserialize)]
struct SessionIndexEntry {
    id: String,
    thread_name: String,
}

#[derive(Deserialize)]
struct HistoryEntry {
    session_id: String,
    text: String,
}

///
pub fn thread_name(thread_id: &str) -> Result<Option<String>> {
    if let Some(name) = thread_name_from(&session_index_path(), thread_id)? {
        return Ok(Some(name));
    }
    first_prompt_from(&history_path(), thread_id)
}

fn thread_name_from(index: &Path, thread_id: &str) -> Result<Option<String>> {
    let file = match std::fs::File::open(index) {
        Ok(file) => file,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e).with_context(|| format!("Failed to read {}", index.display())),
    };
    let mut found = None;
    for line in BufReader::new(file).lines() {
        let line = line.with_context(|| format!("Failed to read {}", index.display()))?;
        let Ok(entry) = serde_json::from_str::<SessionIndexEntry>(&line) else {
            continue;
        };
        if entry.id == thread_id {
            found = Some(entry.thread_name);
        }
    }
    Ok(found)
}

fn first_prompt_from(history: &Path, thread_id: &str) -> Result<Option<String>> {
    let file = match std::fs::File::open(history) {
        Ok(file) => file,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(e).with_context(|| format!("Failed to read {}", history.display())),
    };
    for line in BufReader::new(file).lines() {
        let line = line.with_context(|| format!("Failed to read {}", history.display()))?;
        let Ok(entry) = serde_json::from_str::<HistoryEntry>(&line) else {
            continue;
        };
        if entry.session_id != thread_id {
            continue;
        }
        let text = entry.text.trim();
        if text.chars().count() >= 3 {
            return Ok(Some(text.to_string()));
        }
    }
    Ok(None)
}

pub(crate) fn hook_command(texo: &Path) -> String {
    format!(
        "{} hook --metadata-only --agent codex # texo-hook",
        crate::hooks::shell_quote(&texo.display().to_string())
    )
}


#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn the_latest_codex_thread_name_wins() {
        let dir = tempfile::tempdir().unwrap();
        let index = dir.path().join("session_index.jsonl");
        std::fs::write(
            &index,
            concat!(
                "{\"id\":\"other\",\"thread_name\":\"别的会话\",\"updated_at\":1}\n",
                "{\"id\":\"019f\",\"thread_name\":\"旧标题\",\"updated_at\":2}\n",
                "这行写坏了\n",
                "{\"id\":\"019f\",\"thread_name\":\"修好 Codex 同步\",\"updated_at\":3}\n"
            ),
        )
        .unwrap();

        assert_eq!(
            thread_name_from(&index, "019f").unwrap().as_deref(),
            Some("修好 Codex 同步")
        );
        assert_eq!(thread_name_from(&index, "missing").unwrap(), None);
    }

    #[test]
    fn a_tui_thread_falls_back_to_its_first_meaningful_prompt() {
        let dir = tempfile::tempdir().unwrap();
        let history = dir.path().join("history.jsonl");
        std::fs::write(
            &history,
            concat!(
                "{\"session_id\":\"other\",\"ts\":1,\"text\":\"别的会话\"}\n",
                "写坏了\n",
                "{\"session_id\":\"019f\",\"ts\":2,\"text\":\"是\"}\n",
                "{\"session_id\":\"019f\",\"ts\":3,\"text\":\"修复 Codex tab 标题\"}\n",
                "{\"session_id\":\"019f\",\"ts\":4,\"text\":\"继续\"}\n"
            ),
        )
        .unwrap();

        assert_eq!(
            first_prompt_from(&history, "019f").unwrap().as_deref(),
            Some("修复 Codex tab 标题")
        );
        assert_eq!(first_prompt_from(&history, "missing").unwrap(), None);
    }

}
