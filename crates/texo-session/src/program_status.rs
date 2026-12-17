//! OSC 7501 records are scoped to a PTY. A child report replaces its own record.
use base64::Engine;
use base64::engine::general_purpose::{STANDARD, STANDARD_NO_PAD};
use std::collections::VecDeque;
use texo_proto::program_status::{BlockKind, ProgramRecord, ProgramState};
use texo_proto::{REVIEW_PENDING_REASON, SessionState};

pub const REPLY: &[u8] = b"\x1b]7501;?\x1b\\";

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Report {
    Set(ProgramRecord),
    Clear(String),
}

fn text_value(value: &str, limit: usize) -> Option<String> {
    if value.len() > limit.div_ceil(3) * 4 {
        return None;
    }
    let raw = STANDARD
        .decode(value)
        .or_else(|_| STANDARD_NO_PAD.decode(value))
        .ok()?;
    if raw.len() > limit {
        return None;
    }
    let text = String::from_utf8(raw).ok()?;
    if text.chars().any(char::is_control) {
        return None;
    }
    Some(text.chars().filter(|c| !matches!(c, '\u{061c}' | '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}')).collect())
}

fn with_progress(label: Option<String>, progress: Option<u8>) -> Option<String> {
    match (label, progress) {
        (Some(text), Some(percent)) => Some(format!("{text} · {percent}%")),
        (None, Some(percent)) => Some(format!("{percent}%")),
        (text, None) => text,
    }
}

impl Report {
    pub fn root_idle(&self) -> bool {
        matches!(self, Self::Set(r) if r.id.is_empty() && r.state == ProgramState::Idle)
    }

    pub fn parse(body: &str) -> Option<Self> {
        let (mut state, mut kind, mut id) = ("", "", "");
        let (mut msg, mut progress, mut title, mut app) = (None, None, None, None);
        for field in body.split(':') {
            let Some((key, value)) = field.split_once('=') else {
                continue;
            };
            let (key, value) = (key.trim(), value.trim());
            if key.len() > 16 {
                return None;
            }
            // A malformed record id must never target the root record.
            if key == "id"
                && !value
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b"_.+-/".contains(&c))
            {
                return None;
            }
            if key.is_empty()
                || !key.bytes().all(|c| c.is_ascii_lowercase())
                || !value
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b"_.,+/=-".contains(&c))
            {
                continue;
            }
            match key {
                "state" => state = value,
                "kind" => kind = value,
                "id" => {
                    if value.len() > 128
                        || value.split('/').count() > 8
                        || !value.split('/').all(|s| {
                            !s.is_empty()
                                && s.len() <= 32
                                && s.bytes()
                                    .all(|c| c.is_ascii_alphanumeric() || b"_.+-".contains(&c))
                        })
                    {
                        return None;
                    }
                    id = value;
                }
                "app" if value.len() > 32 => return None,
                "app" => {
                    app = (!value.is_empty()
                        && value
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b"_.+-".contains(&b)))
                    .then(|| value.to_owned())
                }
                "title" => title = Some(text_value(value, 192)?),
                "msg" => msg = Some(text_value(value, 2048)?),
                "progress" => progress = value.parse::<u8>().ok().filter(|p| *p <= 100),
                _ => {}
            }
        }
        let state = match state {
            "clear" => return Some(Self::Clear(id.into())),
            "idle" => ProgramState::Idle,
            "working" => ProgramState::Working,
            "blocked" => ProgramState::Blocked,
            "done" => ProgramState::Done,
            "error" => ProgramState::Error,
            _ => return None,
        };
        let kind = match (state, kind) {
            (ProgramState::Blocked, "permission") => Some(BlockKind::Permission),
            (ProgramState::Blocked, "question") => Some(BlockKind::Question),
            (ProgramState::Blocked, "auth") => Some(BlockKind::Auth),
            _ => None,
        };
        if !matches!(state, ProgramState::Working | ProgramState::Blocked) {
            progress = None;
        }
        Some(Self::Set(ProgramRecord {
            id: id.into(),
            state,
            app,
            inherited_app: None,
            title,
            msg,
            kind,
            progress,
        }))
    }
}

#[derive(Default)]
pub struct Records {
    // Oldest update first, including updates to an existing id.
    entries: VecDeque<ProgramRecord>,
}
impl Records {
    pub fn active(&self) -> bool {
        !self.entries.is_empty()
    }
    pub fn apply(&mut self, report: Report) -> bool {
        match report {
            Report::Clear(id) => {
                let count = self.entries.len();
                self.entries.retain(|r| {
                    !id.is_empty()
                        && r.id != id
                        && !r
                            .id
                            .strip_prefix(&id)
                            .is_some_and(|suffix| suffix.starts_with('/'))
                });
                count != self.entries.len()
            }
            Report::Set(record) => {
                if self.entries.back() == Some(&record) {
                    return false;
                }
                self.entries.retain(|r| r.id != record.id);
                if self.entries.len() == 256 {
                    self.entries.pop_front();
                }
                self.entries.push_back(record);
                true
            }
        }
    }
    pub fn prompt(&mut self) -> bool {
        let count = self.entries.len();
        self.entries.retain(ProgramRecord::retained);
        count != self.entries.len()
    }
    pub fn reset(&mut self) {
        self.entries.clear();
    }

    // Resolve from reported values every time: changing or removing a parent's
    // app also changes its descendants, even when they didn't send a report.
    pub fn snapshot(&self) -> Vec<ProgramRecord> {
        let mut records: Vec<_> = self.entries.iter().rev().cloned().collect();
        records.sort_by_key(|r| std::cmp::Reverse(r.priority()));
        texo_proto::program_status::resolve_apps(&mut records);
        records
    }

    pub fn summary(&self) -> SessionState {
        let Some(r) = self.entries.iter().max_by_key(|r| r.priority()) else {
            return SessionState::Idle;
        };
        let msg = r.msg.clone().filter(|msg| !msg.is_empty());
        match r.state {
            ProgramState::Idle => SessionState::Idle,
            ProgramState::Working => SessionState::Busy {
                what: with_progress(msg, r.progress),
            },
            ProgramState::Blocked => {
                let why = msg.or_else(|| {
                    r.kind.map(|k| {
                        match k {
                            BlockKind::Permission => "等待审批",
                            BlockKind::Auth => "等待登录",
                            BlockKind::Question => "等待回答",
                        }
                        .to_string()
                    })
                });
                SessionState::Waiting {
                    why: with_progress(why, r.progress),
                }
            }
            ProgramState::Done => SessionState::Waiting {
                why: Some(REVIEW_PENDING_REASON.into()),
            },
            ProgramState::Error => SessionState::Waiting {
                why: Some(msg.unwrap_or_else(|| "运行失败".into())),
            },
        }
    }
}
