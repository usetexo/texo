//! An OSC 7501 record. The session host publishes records in display priority
//! order, newest first for ties. Empty id denotes the root.
use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum ProgramState {
    Idle,
    Working,
    Blocked,
    Done,
    Error,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum BlockKind {
    Permission,
    Question,
    Auth,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProgramRecord {
    pub id: String,
    pub state: ProgramState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inherited_app: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub msg: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<BlockKind>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<u8>,
}

impl ProgramRecord {
    pub fn retained(&self) -> bool {
        matches!(self.state, ProgramState::Done | ProgramState::Error)
    }

    pub fn priority(&self) -> u8 {
        match self.state {
            ProgramState::Blocked => 3,
            ProgramState::Working => 2,
            ProgramState::Done | ProgramState::Error => 1,
            ProgramState::Idle => 0,
        }
    }

    pub fn terminal_progress(&self) -> Option<crate::model::TerminalProgress> {
        use crate::model::{ProgressState, TerminalProgress};
        let state = match self.state {
            ProgramState::Working if self.progress.is_none() => ProgressState::Indeterminate,
            ProgramState::Working => ProgressState::Normal,
            ProgramState::Blocked if self.progress.is_some() => ProgressState::Paused,
            _ => return None,
        };
        Some(TerminalProgress {
            state,
            percent: self.progress,
        })
    }
}

pub fn valid_snapshot(records: &[ProgramRecord]) -> bool {
    fn segment(s: &str) -> bool {
        !s.is_empty()
            && s.len() <= 32
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_.+-".contains(&b))
    }
    fn text(s: &str, limit: usize) -> bool {
        s.len() <= limit && !s.chars().any(|c| c.is_control() || matches!(c, '\u{061c}' | '\u{200b}'..='\u{200f}' | '\u{202a}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}'))
    }
    let mut ids = std::collections::HashSet::new();
    records.len() <= 256
        && records.iter().all(|r| {
            ids.insert(&r.id)
                && (r.id.is_empty()
                    || (r.id.len() <= 128
                        && r.id.split('/').count() <= 8
                        && r.id.split('/').all(segment)))
                && r.app.as_deref().is_none_or(segment)
                && r.inherited_app.as_deref().is_none_or(segment)
                && r.title.as_deref().is_none_or(|s| text(s, 192))
                && r.msg.as_deref().is_none_or(|s| text(s, 2048))
                && r.progress.is_none_or(|p| {
                    p <= 100 && matches!(r.state, ProgramState::Working | ProgramState::Blocked)
                })
                && (r.kind.is_none() || r.state == ProgramState::Blocked)
        })
}

/// Stored snapshots can outlive an ancestor (prompt, exit or disconnect).
/// Always resolve from explicitly reported app values, never from cached inheritance.
pub fn resolve_apps(records: &mut [ProgramRecord]) {
    let apps: std::collections::HashMap<_, _> = records
        .iter()
        .filter_map(|r| Some((r.id.clone(), r.app.clone()?)))
        .collect();
    for r in records {
        r.inherited_app = None;
        let mut path = r.id.as_str();
        while r.app.is_none() && !path.is_empty() {
            path = path.rsplit_once('/').map_or("", |(parent, _)| parent);
            if let Some(app) = apps.get(path) {
                r.inherited_app = Some(app.clone());
                break;
            }
        }
    }
}

pub fn retain_results(records: &mut Vec<ProgramRecord>) {
    let before = records.len();
    records.retain(ProgramRecord::retained);
    if before != records.len() {
        resolve_apps(records);
    }
}
