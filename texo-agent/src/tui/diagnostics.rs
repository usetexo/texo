use anyhow::{Context, Result, ensure};
use clap::Parser;
use serde_json::Value;
use std::{
    path::Path,
    process::Command,
    time::{Duration, Instant},
};

pub fn export(session: &str, path: &Path) -> Result<String> {
    crate::edition::require_diagnostics()?;
    ensure!(crate::store::valid_id(session), "No active session");
    let args = crate::Args::parse();
    let mut cmd = Command::new(std::env::current_exe()?);
    if let Some(home) = args.home {
        cmd.arg("--home").arg(home);
    }
    if let Some(config) = args.config {
        cmd.arg("--config").arg(config);
    }
    let result = cmd
        .arg("--cwd")
        .arg(args.cwd)
        .arg("--session")
        .arg(session)
        .args(["logs", "export", "--output"])
        .arg(path)
        .output()?;
    ensure!(
        result.status.success(),
        "Export failed · {}",
        String::from_utf8_lossy(&result.stderr).trim()
    );
    let index = path.join("index.html");
    ensure!(
        !std::fs::read(&index)
            .context("Read exported index.html")?
            .is_empty(),
        "Empty index.html"
    );
    Ok(format!("Exported · {}", index.display()))
}
#[derive(Default)]
pub struct Activity {
    phase: String,
    compact: bool,
    retry: Option<(u64, Instant)>,
}
impl Activity {
    pub fn event(&mut self, e: &Value, now: Instant, live: bool) -> Option<String> {
        let kind = e["type"].as_str()?;
        match kind {
            "model_activity" => {
                self.phase = e["phase"].as_str()?.into();
                self.retry = None;
                if self.phase == "retrying" {
                    let next = e["next_attempt"].as_u64()?;
                    let delay = e["delay_ms"].as_u64()?;
                    if live {
                        self.retry = Some((next, now.checked_add(Duration::from_millis(delay))?));
                    }
                    return Some(format!(
                        "模型自动重试 {} · 等待 {delay}ms",
                        next.saturating_sub(1)
                    ));
                }
                None
            }
            "compaction_started" => {
                self.compact = true;
                Some("压缩进行中".into())
            }
            "context_compacted" => {
                self.compact = false;
                Some(format!(
                    "压缩完成 · {} → {} bytes",
                    e["before_bytes"], e["after_bytes"]
                ))
            }
            "turn_failed" | "turn_cancelled" => {
                self.retry = None;
                let phase = if self.compact {
                    "压缩"
                } else if self.phase.is_empty() {
                    "轮次执行"
                } else {
                    &self.phase
                };
                self.compact = false;
                Some(format!(
                    "{kind} · {phase} · {} · /resend 编辑后重发",
                    e["message"].as_str().or(e["reason"].as_str()).unwrap_or("")
                ))
            }
            "turn_completed" | "session_started" | "turn_started" => {
                *self = Self::default();
                None
            }
            _ => None,
        }
    }
    pub fn countdown(&self, now: Instant) -> Option<String> {
        self.retry.map(|(next, time)| {
            format!(
                "Retry {} · {:.1}s",
                next.saturating_sub(1),
                time.saturating_duration_since(now).as_secs_f64()
            )
        })
    }
}
