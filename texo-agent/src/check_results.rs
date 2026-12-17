//! Opt-in assertions reported by a command, distinct from its process status.
//! These are producer declarations, never proof of test sufficiency or quality.
use anyhow::{Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::Value;

const PREFIX: &[u8] = b"TEXO_CHECK_RESULT ";
const LINE_LIMIT: usize = 4096;
const RESULT_LIMIT: usize = 24;
const REPORT_LIMIT: usize = 16 * 1024;

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct CheckResult {
    pub id: String,
    pub expected: Value,
    pub observed: Value,
    pub passed: bool,
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq)]
pub struct Report {
    pub checks: Vec<CheckResult>,
    pub errors: Vec<String>,
}

impl Report {
    pub fn status(&self) -> &'static str {
        if !self.errors.is_empty() {
            "invalid"
        } else if self.checks.iter().any(|c| !c.passed) {
            "failed"
        } else if self.checks.is_empty() {
            "unreported"
        } else {
            "passed"
        }
    }

    pub fn require_pass(&self, result_id: Option<&str>) -> Result<()> {
        if !self.errors.is_empty() {
            bail!(
                "Structured check results are invalid: {}",
                self.errors.join("; ")
            );
        }
        if let Some(id) = result_id {
            let check = self
                .checks
                .iter()
                .find(|c| c.id == id)
                .ok_or_else(|| anyhow::anyhow!("No reported check result with ID {id}"))?;
            if !check.passed {
                bail!("Reported check {id} failed despite the command's exit status");
            }
        } else if self.checks.iter().any(|c| !c.passed) {
            bail!(
                "The command reported failed checks; record the failure or select a distinct passing result_id with its actual scope"
            );
        }
        Ok(())
    }
}

/// Parse before presentation trimming, including markers split across reads.
/// Ordinary stdout/JSON is never guessed to be a test report.
#[derive(Default)]
pub struct Collector {
    line: Vec<u8>,
    overflow: bool,
    report_bytes: usize,
    report: Report,
}

impl Collector {
    pub fn feed(&mut self, bytes: &[u8]) {
        for part in bytes.split_inclusive(|b| *b == b'\n') {
            let keep = part.len().min(LINE_LIMIT.saturating_sub(self.line.len()));
            self.line.extend_from_slice(&part[..keep]);
            self.overflow |= keep != part.len();
            if part.last() == Some(&b'\n') {
                self.end_line();
            }
        }
    }

    fn error(&mut self, message: &str) {
        if self.report.errors.len() < 4 {
            self.report.errors.push(message.into());
        }
    }

    fn end_line(&mut self) {
        if self.line.starts_with(PREFIX) {
            self.report_bytes = self.report_bytes.saturating_add(self.line.len());
            if self.overflow || self.report_bytes > REPORT_LIMIT {
                self.error("Check report exceeds its 4096-byte line or 16-KiB total limit");
            } else if self.report.checks.len() >= RESULT_LIMIT {
                self.error("Check report exceeds 24 results");
            } else {
                let parsed = serde_json::from_slice::<Value>(&self.line[PREFIX.len()..]);
                let check = parsed
                    .ok()
                    .filter(|v| v.get("expected").is_some() && v.get("observed").is_some())
                    .and_then(|v| serde_json::from_value::<CheckResult>(v).ok());
                match check {
                    Some(check) if !check.id.trim().is_empty() && check.id.chars().count() <= 64 => {
                        if self.report.checks.iter().any(|c| c.id == check.id) {
                            self.error("Duplicate check result ID; emit each result once per command");
                        } else { self.report.checks.push(check); }
                    }
                    _ => self.error("Check result needs id (1-64 nonblank characters), expected, observed and boolean passed"),
                }
            }
        }
        self.line.clear();
        self.overflow = false;
    }

    pub fn finish(mut self) -> Report {
        if !self.line.is_empty() {
            self.end_line();
        }
        self.report
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_explicit_complete_results_count_and_stream_boundaries_do_not_matter() {
        let mut c = Collector::default();
        c.feed(b"{\"passed\":false}\nTEXO_CHE");
        c.feed(b"CK_RESULT {\"id\":\"roundtrip\",\"expected\":null,\"observed\":0,\"passed\":false}\r\n");
        c.feed(b"TEXO_CHECK_RESULT {\"id\":\"boot\",\"expected\":true,\"observed\":true,\"passed\":true}");
        let r = c.finish();
        assert_eq!(r.status(), "failed");
        assert_eq!(r.checks.len(), 2);
        assert!(r.require_pass(None).is_err());
        assert!(r.require_pass(Some("boot")).is_ok());
        assert!(r.require_pass(Some("roundtrip")).is_err());
        assert!(r.require_pass(Some("invented")).is_err());
    }

    #[test]
    fn malformed_duplicate_and_oversized_reports_cannot_hide_a_failure() {
        for text in [
            "TEXO_CHECK_RESULT {}".into(),
            "TEXO_CHECK_RESULT {\"id\":\"x\",\"expected\":1,\"passed\":true}".into(),
            "TEXO_CHECK_RESULT {\"id\":\"x\",\"expected\":1,\"observed\":1,\"passed\":\"true\"}".into(),
            "TEXO_CHECK_RESULT ".to_owned() + &"x".repeat(LINE_LIMIT),
            "TEXO_CHECK_RESULT {\"id\":\"x\",\"expected\":1,\"observed\":0,\"passed\":false}\nTEXO_CHECK_RESULT {\"id\":\"x\",\"expected\":1,\"observed\":1,\"passed\":true}".into(),
        ] {
            let mut c = Collector::default(); c.feed(text.as_bytes());
            let r = c.finish();
            assert_eq!(r.status(), "invalid", "{text}");
            assert!(r.require_pass(None).is_err());
        }
        let mut c = Collector::default();
        c.feed(&vec![b'x'; LINE_LIMIT * 2]);
        assert_eq!(c.finish().status(), "unreported");
    }

    #[test]
    fn report_count_and_total_bytes_are_bounded_and_never_report_pass_after_overflow() {
        for payload in [String::new(), "x".repeat(700)] {
            let mut c = Collector::default();
            for n in 0..100 {
                let row = serde_json::json!({"id":n.to_string(),"expected":payload,
                    "observed":payload,"passed":true});
                c.feed(format!("TEXO_CHECK_RESULT {row}\n").as_bytes());
            }
            let report = c.finish();
            assert_eq!(report.status(), "invalid");
            assert!(report.checks.len() <= RESULT_LIMIT);
            assert!(report.errors.len() <= 4);
        }
    }
}
