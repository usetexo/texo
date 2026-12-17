//! Kimi Code 2.4.1 returns ACP `end_turn` even when its model request failed.
//! Recover the outcome from this session's structured main-agent journal only.
//! Never infer failure from an empty reply, stderr, or another session's logs.
use serde_json::Value;
use std::path::PathBuf;
use tokio::io::{AsyncReadExt, AsyncSeekExt};

const TAIL_BYTES: u64 = 256 * 1024;

pub(crate) struct Journal {
    root: PathBuf,
    session: String,
    path: Option<PathBuf>,
    offset: Option<u64>,
}

pub(crate) struct Failure {
    pub message: &'static str,
    pub code: &'static str,
    pub turn_id: u64,
}

pub(crate) fn kimi_home() -> Option<PathBuf> {
    kimi_home_with(std::env::var_os("KIMI_CODE_HOME"), std::env::var_os("HOME"))
}

fn kimi_home_with(
    kimi_code_home: Option<std::ffi::OsString>,
    home: Option<std::ffi::OsString>,
) -> Option<PathBuf> {
    kimi_code_home
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| home.filter(|v| !v.is_empty()).map(|v| PathBuf::from(v).join(".kimi-code")))
}

impl Journal {
    pub fn from_env(session: &str) -> Option<Self> {
        kimi_home().map(|home| Self::new(home.join("sessions"), session))
    }

    fn new(root: PathBuf, session: &str) -> Self {
        Self { root, session: session.into(), path: None, offset: None }
    }

    async fn locate(&mut self) -> Option<PathBuf> {
        if let Some(path) = &self.path { return Some(path.clone()); }
        if !texo_proto::model::valid_agent_id(&self.session) { return None; }
        let mut workspaces = tokio::fs::read_dir(&self.root).await.ok()?;
        // Resolve once per session; no recursive scan and no reading other journals.
        for _ in 0..4096 {
            let Some(workspace) = workspaces.next_entry().await.ok()? else { break };
            let directory = workspace.path().join(&self.session);
            if tokio::fs::metadata(&directory).await.is_ok_and(|m| m.is_dir()) {
                let path = directory.join("agents/main/wire.jsonl");
                self.path = Some(path.clone());
                return Some(path);
            }
        }
        None
    }

    /// Taken immediately before session/prompt, including on resumed/forked sessions.
    pub async fn checkpoint(&mut self) {
        self.offset = None;
        let Some(path) = self.locate().await else { return };
        self.offset = match tokio::fs::metadata(path).await {
            Ok(meta) if meta.is_file() => Some(meta.len()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Some(0),
            _ => None,
        };
    }

    pub async fn failure(&mut self) -> Option<Failure> {
        let offset = self.offset.take()?;
        let path = self.path.as_ref()?;
        // Kimi queues journal writes: ACP can reply before turn.ended reaches disk.
        // Bound the wait and only re-read when the file grows. This never retries
        // the model request or waits for a missing journal indefinitely.
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_millis(500);
        let mut previous_length = None;
        loop {
            if let Some(outcome) = Self::read_outcome(path, offset, &mut previous_length).await {
                return outcome;
            }
            if tokio::time::Instant::now() >= deadline { return None; }
            tokio::time::sleep(std::time::Duration::from_millis(25)).await;
        }
    }

    async fn read_outcome(path: &std::path::Path, offset: u64, previous_length: &mut Option<u64>) -> Option<Option<Failure>> {
        let mut file = tokio::fs::File::open(path).await.ok()?;
        let length = file.metadata().await.ok()?.len();
        if length <= offset || *previous_length == Some(length) { return None; }
        *previous_length = Some(length);
        let start = offset.max(length.saturating_sub(TAIL_BYTES));
        file.seek(std::io::SeekFrom::Start(start)).await.ok()?;
        let mut bytes = Vec::new();
        file.take(length - start).read_to_end(&mut bytes).await.ok()?;
        // An incomplete leading/trailing record cannot establish an outcome.
        let bytes = if start > offset {
            &bytes[bytes.iter().position(|b| *b == b'\n')? + 1..]
        } else { &bytes[..] };
        let mut outcome = None;
        for line in bytes.split_inclusive(|b| *b == b'\n') {
            if !line.ends_with(b"\n") { continue; }
            let Ok(row) = serde_json::from_slice::<Value>(line) else { continue };
            if row["type"] != "turn.ended" || row["agentId"] != "main" { continue; }
            let Some(turn_id) = row["turnId"].as_u64() else { continue };
            outcome = if row["reason"] == "failed" {
                let quota = row["error"]["name"] == "APIProviderQuotaExhaustedError";
                let five_hour = quota && row["error"]["message"].as_str()
                    .is_some_and(|m| m.contains("You've reached your 5-hour usage limit."));
                Some(Some(Failure {
                    message: if five_hour {
                        "Kimi Code's 5-hour quota is exhausted; this turn was interrupted. Wait for the current quota window to reset, or review plan and add-on options in Kimi before continuing."
                    } else if quota {
                        "Kimi Code quota is exhausted; this turn was interrupted. Wait for the quota to reset, or review plan usage in Kimi before continuing."
                    } else {
                        "Kimi Code did not complete this turn. Check the Kimi session diagnostics, resolve the issue, then continue."
                    },
                    code: if quota { "quota_exhausted" } else { "kimi_turn_failed" },
                    turn_id,
                }))
            } else { Some(None) };
        }
        outcome
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use tokio::io::AsyncWriteExt;

    fn ended(agent: &str, reason: &str, name: &str, message: &str) -> Value {
        json!({"type":"turn.ended","agentId":agent,"turnId":7,"reason":reason,
            "error":{"name":name,"message":message}})
    }
    async fn fixture() -> (tempfile::TempDir, Journal, PathBuf) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("wd_fixture/session_fixture/agents/main/wire.jsonl");
        tokio::fs::create_dir_all(path.parent().unwrap()).await.unwrap();
        let journal = Journal::new(dir.path().into(), "session_fixture");
        (dir, journal, path)
    }
    async fn append(path: &std::path::Path, row: Value) {
        let mut file = tokio::fs::OpenOptions::new().create(true).append(true).open(path).await.unwrap();
        file.write_all(format!("{row}\n").as_bytes()).await.unwrap();
        // write_all can finish before Tokio's blocking file write reaches disk.
        // Each fixture append must be visible before the next checkpoint.
        file.flush().await.unwrap();
    }

    #[tokio::test]
    async fn exhausted_quota_is_actionable_without_echoing_upstream_secrets() {
        let (_dir, mut journal, path) = fixture().await;
        journal.checkpoint().await;
        append(&path, ended("main", "failed", "APIProviderQuotaExhaustedError",
            "429 You've reached your 5-hour usage limit. sk-secret")).await;
        let failure = journal.failure().await.unwrap();
        assert_eq!(failure.code, "quota_exhausted");
        assert!(failure.message.contains("5-hour quota is exhausted"));
        assert!(!failure.message.contains("sk-secret"));
        assert!(journal.failure().await.is_none(), "each checkpoint is consumed once");
    }

    #[tokio::test]
    async fn history_children_and_successful_recovery_do_not_reuse_old_failure() {
        let (_dir, mut journal, path) = fixture().await;
        let quota = ended("main", "failed", "APIProviderQuotaExhaustedError", "quota");
        append(&path, quota.clone()).await;
        journal.checkpoint().await;
        append(&path, ended("child", "failed", "APIProviderQuotaExhaustedError", "quota")).await;
        assert!(journal.failure().await.is_none());
        journal.checkpoint().await;
        append(&path, quota).await;
        append(&path, ended("main", "completed", "", "")).await;
        assert!(journal.failure().await.is_none());
        journal.checkpoint().await;
        assert!(journal.failure().await.is_none());
    }

    #[tokio::test]
    async fn large_turns_only_read_a_bounded_tail_and_ignore_partial_records() {
        let (_dir, mut journal, path) = fixture().await;
        journal.checkpoint().await;
        tokio::fs::write(&path, vec![b'x'; TAIL_BYTES as usize + 100]).await.unwrap();
        append(&path, json!(null)).await;
        append(&path, ended("main", "failed", "NetworkError", "private detail")).await;
        let failure = journal.failure().await.unwrap();
        assert_eq!(failure.code, "kimi_turn_failed");
        journal.checkpoint().await;
        let mut file = tokio::fs::OpenOptions::new().append(true).open(&path).await.unwrap();
        file.write_all(ended("main", "failed", "NetworkError", "").to_string().as_bytes()).await.unwrap();
        file.flush().await.unwrap();
        assert!(journal.failure().await.is_none());
    }

    #[tokio::test]
    async fn missing_or_truncated_journal_does_not_invent_an_outcome() {
        let (_dir, mut journal, path) = fixture().await;
        journal.checkpoint().await;
        assert!(journal.failure().await.is_none());
        append(&path, ended("main", "completed", "", "")).await;
        journal.checkpoint().await;
        tokio::fs::write(&path, b"{}\n").await.unwrap();
        assert!(journal.failure().await.is_none());
    }

    #[tokio::test]
    async fn delayed_journal_flush_after_acp_reply_is_still_reported() {
        let (_dir, mut journal, path) = fixture().await;
        journal.checkpoint().await;
        let writer = tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(75)).await;
            append(&path, ended("main", "failed", "APIProviderQuotaExhaustedError", "weekly quota")).await;
        });
        let failure = journal.failure().await.unwrap();
        writer.await.unwrap();
        assert_eq!(failure.code, "quota_exhausted");
        assert!(!failure.message.contains("5-hour"), "unknown quota window stays unspecified");
    }

    #[tokio::test]
    async fn quoted_errors_and_other_sessions_do_not_establish_failure() {
        let (dir, mut journal, path) = fixture().await;
        journal.checkpoint().await;
        append(&path, json!({"type":"context.append_message","agentId":"main",
            "message":{"role":"assistant","content":"APIProviderQuotaExhaustedError"}})).await;
        let foreign = dir.path().join("wd_fixture/session_foreign/agents/main/wire.jsonl");
        tokio::fs::create_dir_all(foreign.parent().unwrap()).await.unwrap();
        append(&foreign, ended("main", "failed", "APIProviderQuotaExhaustedError", "quota")).await;
        assert!(journal.failure().await.is_none());
    }

    #[test]
    fn kimi_home_prefers_kimi_code_home_over_home() {
        assert_eq!(
            kimi_home_with(Some("/custom/kimi".into()), Some("/home/u".into())),
            Some(PathBuf::from("/custom/kimi"))
        );
        assert_eq!(
            kimi_home_with(Some("".into()), Some("/home/u".into())),
            Some(PathBuf::from("/home/u/.kimi-code"))
        );
    }
}
