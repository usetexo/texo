//! Bounded transport receipts in the original Store header. A marked receipt
//! certifies only the original turn's cancel flag, never a later terminal.
use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub request_id: String,
    pub runtime_epoch: String,
    pub expected_turn_id: String,
}
impl Request {
    pub fn valid(&self) -> bool {
        crate::configuration_receipts::uuid(&self.request_id)
            && token(&self.runtime_epoch)
            && token(&self.expected_turn_id)
    }
}
fn token(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 256
        && s.bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
}
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Outcome {
    CancelMarked,
    NotApplied,
    Unknown,
}
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum Reason {
    Marked,
    Reserved,
    NotRecorded,
    RuntimeChanged,
    TurnChanged,
    NotRunning,
    AlreadyCancelling,
    UnsupportedScope,
    StorageUnconfirmed,
}
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
pub struct Receipt {
    pub request: Request,
    pub session_id: String,
    pub outcome: Outcome,
    pub reason: Reason,
}
#[derive(Debug, PartialEq, Eq)]
pub enum Error {
    InvalidRequest,
    RequestConflict,
    Capacity,
}
impl Error {
    pub fn code(&self) -> &'static str {
        match self {
            Self::InvalidRequest => "invalid_request",
            Self::RequestConflict => "request_conflict",
            Self::Capacity => "capacity",
        }
    }
}
pub enum Reservation {
    New,
    Existing(Receipt),
}
#[derive(Clone, Debug, Default, Deserialize, Serialize)]
pub struct Ledger {
    runtime_epoch: String,
    session_id: String,
    records: Vec<Receipt>,
}
impl Ledger {
    pub fn start(&mut self, runtime: &str, session: &str) {
        self.runtime_epoch = runtime.into();
        self.session_id = session.into();
        self.records.clear();
    }
    pub fn current(&self, runtime: &str) -> bool {
        self.runtime_epoch == runtime
    }
    pub fn unknown(&self, request: &Request, reason: Reason) -> Receipt {
        Receipt {
            request: request.clone(),
            session_id: self.session_id.clone(),
            outcome: Outcome::Unknown,
            reason,
        }
    }
    /// Absence is unknown, not a fence and never evidence of non-execution.
    pub fn query(&self, request: &Request) -> Result<Receipt, Error> {
        if !request.valid() {
            return Err(Error::InvalidRequest);
        }
        if let Some(r) = self
            .records
            .iter()
            .find(|r| r.request.request_id == request.request_id)
        {
            if r.request != *request {
                return Err(Error::RequestConflict);
            }
            return Ok(r.clone());
        }
        if request.runtime_epoch != self.runtime_epoch {
            return Ok(self.unknown(request, Reason::RuntimeChanged));
        }
        Ok(self.unknown(request, Reason::NotRecorded))
    }
    pub fn reserve(&mut self, request: &Request) -> Result<Reservation, Error> {
        let known = self.query(request)?;
        if known.reason != Reason::NotRecorded {
            return Ok(Reservation::Existing(known));
        }
        // Never evict even an unknown UUID to make its delayed replay writable.
        if self.records.len() >= 256 {
            return Err(Error::Capacity);
        }
        self.records.push(self.unknown(request, Reason::Reserved));
        Ok(Reservation::New)
    }
    pub fn settle(&mut self, request: &Request, outcome: Outcome, reason: Reason) -> Receipt {
        let r = self
            .records
            .iter_mut()
            .find(|r| r.request == *request)
            .expect("reserved original request");
        if r.outcome == Outcome::Unknown {
            r.outcome = outcome;
            r.reason = reason;
        }
        r.clone()
    }
    /// A failed commit cannot certify a result, even if the cancel flag changed.
    /// This is only used for the new reservation being committed, never a cached
    /// terminal receipt. Its in-memory claim still permanently blocks replay.
    pub fn uncertain(&mut self, request: &Request) -> Receipt {
        let r = self
            .records
            .iter_mut()
            .find(|r| r.request == *request)
            .expect("reserved original request");
        r.outcome = Outcome::Unknown;
        r.reason = Reason::StorageUnconfirmed;
        r.clone()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn request(n: usize) -> Request {
        Request {
            request_id: format!("{n:08x}-0000-4000-8000-000000000000"),
            runtime_epoch: "runtime-a".into(),
            expected_turn_id: "turn-a".into(),
        }
    }
    #[test]
    fn ledger_absence_is_unknown_and_does_not_fence_later_execution() {
        let mut l = Ledger::default();
        l.start("runtime-a", "session-a");
        let r = request(1);
        assert_eq!(l.query(&r).unwrap().reason, Reason::NotRecorded);
        assert!(matches!(l.reserve(&r).unwrap(), Reservation::New));
        assert_eq!(l.query(&r).unwrap().outcome, Outcome::Unknown);
        l.settle(&r, Outcome::CancelMarked, Reason::Marked);
        assert!(matches!(
            l.reserve(&r).unwrap(),
            Reservation::Existing(Receipt {
                outcome: Outcome::CancelMarked,
                ..
            })
        ));
        let mut changed = r.clone();
        changed.expected_turn_id = "turn-b".into();
        assert_eq!(l.query(&changed), Err(Error::RequestConflict));
        assert!(matches!(l.reserve(&changed), Err(Error::RequestConflict)));
        changed = r.clone();
        changed.runtime_epoch = "runtime-b".into();
        assert_eq!(l.query(&changed), Err(Error::RequestConflict));
        assert!(matches!(l.reserve(&changed), Err(Error::RequestConflict)));
    }
    #[test]
    fn ledger_round_trip_capacity_and_new_epoch_cannot_reconstruct_old_claims() {
        let mut l = Ledger::default();
        l.start("runtime-a", "session-a");
        for n in 0..256 {
            assert!(matches!(l.reserve(&request(n)).unwrap(), Reservation::New));
        }
        assert!(matches!(l.reserve(&request(256)), Err(Error::Capacity)));
        let mut restored: Ledger =
            serde_json::from_slice(&serde_json::to_vec(&l).unwrap()).unwrap();
        assert!(matches!(
            restored.reserve(&request(0)).unwrap(),
            Reservation::Existing(_)
        ));
        restored.start("runtime-b", "session-b");
        assert_eq!(
            restored.query(&request(0)).unwrap().reason,
            Reason::RuntimeChanged
        );
        assert!(matches!(
            restored.reserve(&request(0)).unwrap(),
            Reservation::Existing(Receipt {
                outcome: Outcome::Unknown,
                ..
            })
        ));
        assert_eq!(restored.records.len(), 0);
    }
    #[test]
    fn request_has_only_bounded_original_ids() {
        let r = request(1);
        assert!(r.valid());
        for id in ["", "ABCDEFAB-0000-4000-8000-000000000001", "../../request"] {
            let mut bad = r.clone();
            bad.request_id = id.into();
            assert!(!bad.valid());
        }
        for id in ["", "turn\nnext", "turn text", &"t".repeat(257)] {
            let mut bad = r.clone();
            bad.expected_turn_id = id.into();
            assert!(!bad.valid());
        }
        let mut raw = serde_json::to_value(r).unwrap();
        raw["text"] = "forbidden".into();
        assert!(serde_json::from_value::<Request>(raw).is_err());
    }
}
