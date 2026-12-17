//! Detect only extreme, exact repetition in reasoning, never source/tool data.
use anyhow::{Context, Result, bail};
use std::{cell::RefCell, future::Future, time::Duration};
tokio::task_local! { static GUARD: RefCell<Guard>; }

#[derive(Debug)]
pub struct DegenerateOutput;
impl std::fmt::Display for DegenerateOutput {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Model reasoning repeated the same fragment excessively; generation interrupted before executing tools")
    }
}
impl std::error::Error for DegenerateOutput {}

#[derive(Default)]
struct Guard {
    block: String,
    tail: Vec<u8>,
    unchecked: usize,
}
impl Guard {
    fn push(&mut self, block: &str, text: &str) -> Result<()> {
        if self.block != block {
            self.tail.clear();
            self.block = block.into();
            self.unchecked = 0;
        }
        // Chunk the incoming delta as well: JSON responses may contain a whole
        // thought, and repeated text must not disappear behind a trailing sentence.
        for chunk in text.as_bytes().chunks(256) {
            self.tail.extend_from_slice(chunk);
            if self.tail.len() > 8192 {
                self.tail.drain(..self.tail.len() - 8192);
            }
            self.unchecked += chunk.len();
            if self.unchecked < 256 {
                continue;
            }
            self.unchecked = 0;
            for period in 1..=128 {
                let span = 2048.max(period * 32);
                if self.tail.len() < span {
                    continue;
                }
                let sample = &self.tail[self.tail.len() - span..];
                if sample
                    .iter()
                    .enumerate()
                    .all(|(i, b)| *b == sample[i % period])
                {
                    return Err(DegenerateOutput.into());
                }
            }
        }
        Ok(())
    }
}

pub async fn watch<T>(future: impl Future<Output = Result<T>>) -> Result<T> {
    GUARD.scope(RefCell::new(Guard::default()), future).await
}
pub fn reasoning(block: &str, text: &str) -> Result<()> {
    GUARD
        .try_with(|guard| guard.borrow_mut().push(block, text))
        .unwrap_or(Ok(()))
}

pub fn budget() -> Result<Option<Duration>> {
    parse_budget(
        std::env::var("TEXO_AGENT_GENERATION_TIMEOUT_MS")
            .ok()
            .as_deref(),
    )
}
fn parse_budget(raw: Option<&str>) -> Result<Option<Duration>> {
    let millis: u64 = raw.map(str::parse).transpose()
        .context("TEXO_AGENT_GENERATION_TIMEOUT_MS must be an integer (0 disables the cumulative deadline)")?
        // A live stream can legitimately spend more than ten minutes reasoning
        // and assembling a large tool call. Transport idle timers still bound
        // stalled connections; a cumulative wall-clock limit is opt-in.
        .unwrap_or(0);
    if millis > 86_400_000 {
        bail!("TEXO_AGENT_GENERATION_TIMEOUT_MS must be 0..86400000");
    }
    Ok((millis != 0).then(|| Duration::from_millis(millis)))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn detects_repetition_across_deltas_but_allows_long_distinct_reasoning() {
        let mut guard = Guard::default();
        for i in 0..10_000 {
            guard
                .push(
                    "thought",
                    &format!("Compare case {i} with observation {}. ", i * i),
                )
                .unwrap();
        }
        let mut repeated = Guard::default();
        assert!((0..5000).any(|_| repeated.push("thought", "= ").is_err()));
        assert!(
            Guard::default()
                .push("thought", &("重复同一句推理。".repeat(500) + "now done"))
                .is_err()
        );
    }

    #[test]
    fn cumulative_deadline_is_opt_in_and_explicit_limits_are_preserved() {
        assert_eq!(parse_budget(None).unwrap(), None);
        assert_eq!(parse_budget(Some("0")).unwrap(), None);
        assert_eq!(
            parse_budget(Some("600000")).unwrap(),
            Some(Duration::from_secs(600))
        );
        assert_eq!(
            parse_budget(Some("86400000")).unwrap(),
            Some(Duration::from_secs(86400))
        );
        for invalid in ["oops", "-1", "86400001"] {
            assert!(parse_budget(Some(invalid)).is_err());
        }
    }
}
