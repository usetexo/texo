//!
//!
//!
//!

use std::collections::HashMap;
use std::time::{Duration, Instant};

use texo_proto::SessionId;

pub const QUIET: Duration = Duration::from_millis(1200);
pub const SETTLE: Duration = Duration::from_millis(1500);
pub const MAX_WAIT: Duration = Duration::from_secs(10);

#[derive(Debug, PartialEq, Eq)]
pub enum Offer {
    Now,
    Held,
}

#[derive(Default)]
pub struct TitleGate {
    sessions: HashMap<SessionId, Entry>,
}

struct Entry {
    last_applied: Instant,
    pending: Option<Pending>,
}

struct Pending {
    title: Option<String>,
    burst_start: Instant,
    last_change: Instant,
}

impl Pending {
    fn deadline(&self) -> Instant {
        (self.last_change + SETTLE).min(self.burst_start + MAX_WAIT)
    }
}

impl TitleGate {
    pub fn offer(
        &mut self,
        id: &SessionId,
        title: Option<String>,
        current: Option<&str>,
        now: Instant,
    ) -> Offer {
        if let Some(entry) = self.sessions.get_mut(id) {
            if let Some(pending) = &mut entry.pending {
                if pending.title != title {
                    pending.title = title;
                    pending.last_change = now;
                }
                return Offer::Held;
            }
            if title.as_deref() == current {
                return Offer::Now;
            }
            if now < entry.last_applied + QUIET {
                entry.pending = Some(Pending {
                    title,
                    burst_start: now,
                    last_change: now,
                });
                return Offer::Held;
            }
            entry.last_applied = now;
            return Offer::Now;
        }
        if title.as_deref() != current {
            self.sessions.insert(
                id.clone(),
                Entry {
                    last_applied: now,
                    pending: None,
                },
            );
        }
        Offer::Now
    }

    pub fn deadline(&self) -> Option<Instant> {
        self.sessions
            .values()
            .filter_map(|e| e.pending.as_ref().map(Pending::deadline))
            .min()
    }

    ///
    pub fn take_due(&mut self, now: Instant) -> Vec<(SessionId, Option<String>)> {
        let mut due = Vec::new();
        for (id, entry) in &mut self.sessions {
            if entry.pending.as_ref().is_some_and(|p| now >= p.deadline()) {
                let pending = entry.pending.take().expect("Previously checked as Some");
                entry.last_applied = now;
                due.push((id.clone(), pending.title));
            }
        }
        self.sessions
            .retain(|_, e| e.pending.is_some() || now < e.last_applied + QUIET);
        due
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn id() -> SessionId {
        SessionId::from_raw("e8rxys")
    }

    const ACTION: [&str; 2] = ["[ ! ] Action Required", "[ . ] Action Required"];

    #[test]
    fn a_lone_change_applies_at_once() {
        let mut gate = TitleGate::default();
        let t0 = Instant::now();
        assert_eq!(gate.offer(&id(), Some("~/proj".into()), None, t0), Offer::Now);
        let t1 = t0 + SETTLE;
        assert_eq!(
            gate.offer(&id(), Some("cargo test".into()), Some("~/proj"), t1),
            Offer::Now
        );
        assert_eq!(gate.deadline(), None, "什么都没压着");
    }

    #[test]
    fn a_blinking_title_is_let_through_about_every_ten_seconds() {
        let mut gate = TitleGate::default();
        let t0 = Instant::now();
        let mut ledger: Option<String> = Some(ACTION[1].into());
        let mut applied = 0;
        for second in 0..40u64 {
            let now = t0 + Duration::from_secs(second);
            for (sid, title) in gate.take_due(now) {
                assert_eq!(sid, id());
                ledger = title;
                applied += 1;
            }
            let title = Some(ACTION[(second % 2) as usize].to_string());
            if gate.offer(&id(), title.clone(), ledger.as_deref(), now) == Offer::Now {
                if ledger != title {
                    applied += 1;
                }
                ledger = title;
            }
        }
        assert!(
            (3..=6).contains(&applied),
            "40 秒放出了 {applied} 条，该是十秒一条左右"
        );
    }

    #[test]
    fn once_the_blinking_stops_the_last_value_arrives() {
        let mut gate = TitleGate::default();
        let t0 = Instant::now();
        assert_eq!(gate.offer(&id(), Some(ACTION[0].into()), None, t0), Offer::Now);
        let t1 = t0 + Duration::from_millis(900);
        assert_eq!(
            gate.offer(&id(), Some("codex".into()), Some(ACTION[0]), t1),
            Offer::Held
        );
        assert!(gate.take_due(t1 + SETTLE - Duration::from_millis(1)).is_empty(), "还没坐稳");
        assert_eq!(
            gate.take_due(t1 + SETTLE),
            vec![(id(), Some("codex".to_string()))],
            "停下来之后最后那个值要到"
        );
        assert_eq!(gate.deadline(), None);
    }

    #[test]
    fn repeating_the_ledger_value_does_not_start_a_burst() {
        let mut gate = TitleGate::default();
        let t0 = Instant::now();
        assert_eq!(gate.offer(&id(), Some("zsh".into()), Some("zsh"), t0), Offer::Now);
        let t1 = t0 + Duration::from_millis(200);
        assert_eq!(gate.offer(&id(), Some("vim".into()), Some("zsh"), t1), Offer::Now);
    }

    #[test]
    fn quiet_sessions_are_forgotten() {
        let mut gate = TitleGate::default();
        let t0 = Instant::now();
        gate.offer(&id(), Some("a".into()), None, t0);
        gate.take_due(t0 + QUIET);
        assert!(gate.sessions.is_empty(), "早就安静下来的会话不该一直挂在表里");
    }
}
