//! Scalar observations of the original runtime journal. This protocol neither
//! sends input nor proves host admission, delivery, or a completed agent turn.
use serde::{Deserialize, Serialize};

pub const MAX_TEXT_BYTES: usize = 65_536;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Baseline {
    pub epoch: String,
    /// Decimal UInt64, including zero, without leading zeroes.
    pub sequence: String,
}

impl Baseline {
    pub fn sequence_number(&self) -> Option<u64> {
        let value = self.sequence.parse::<u64>().ok()?;
        (value.to_string() == self.sequence).then_some(value)
    }

    pub fn valid(&self) -> bool {
        !self.epoch.is_empty()
            && self.epoch.len() <= 256
            && !self.epoch.contains('\0')
            && self.sequence_number().is_some()
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum Query {
    Baseline {},
    Consumed {
        baseline: Baseline,
        request_id: String,
        text_hash: String,
    },
}

impl Query {
    pub fn valid(&self) -> bool {
        match self {
            Self::Baseline {} => true,
            Self::Consumed {
                baseline,
                request_id,
                text_hash,
            } => {
                baseline.valid()
                    && crate::agent_session::valid_request_id(request_id)
                    && text_hash.len() == 64
                    && text_hash
                        .bytes()
                        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            }
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub origin: crate::runtime::Origin,
    pub query: Query,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Proof {
    pub epoch: String,
    pub sequence: String,
    pub request_id: String,
    pub text_hash: String,
}

/// Missing journal is explicitly null, not a fabricated sequence zero.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Reply {
    pub origin: crate::runtime::Origin,
    pub baseline: Option<Baseline>,
    pub proof: Option<Proof>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::broker::{Envelope, Request as BrokerRequest};
    use serde_json::json;

    fn origin() -> serde_json::Value {
        json!({"protocol":1,"machine":"local","source":{"protocol":1,"resource":"r","root":"root","incarnation":"owner"},"session":"abc123","created":1,"kind":"agent_stream"})
    }

    #[test]
    fn exact_wire_round_trip_including_the_original_envelope() {
        let value = json!({"seq":9,"req":"read_runtime_draft_proof","origin":origin(),"query":{"kind":"baseline"}});
        let request: Envelope<BrokerRequest> = serde_json::from_value(value.clone()).unwrap();
        assert_eq!(request.seq, Some(9));
        let BrokerRequest::ReadRuntimeDraftProof(ref command) = request.body else {
            panic!("typed request")
        };
        assert_eq!(command.query, Query::Baseline {});
        assert_eq!(serde_json::to_value(request).unwrap(), value);
        let reply = crate::broker::Response::RuntimeDraftProof(Reply {
            origin: serde_json::from_value(origin()).unwrap(),
            baseline: None,
            proof: None,
        });
        let encoded = serde_json::to_value(reply).unwrap();
        assert_eq!(encoded["res"], "runtime_draft_proof");
        assert!(encoded["baseline"].is_null() && encoded["proof"].is_null());
    }

    #[test]
    fn no_extra_write_fields_or_imprecise_sequence() {
        for mutation in [
            json!({"req":"read_runtime_draft_proof","origin":origin(),"query":{"kind":"baseline"},"text":"never accepted"}),
            json!({"req":"read_runtime_draft_proof","origin":origin(),"query":{"kind":"baseline","send":true}}),
            json!({"req":"read_runtime_draft_proof","origin":origin(),"query":{"kind":"consumed","baseline":{"epoch":"e","sequence":9007199254740993_u64},"request_id":"r","text_hash":"0".repeat(64)}}),
        ] {
            assert!(
                serde_json::from_value::<BrokerRequest>(mutation.clone()).is_err(),
                "unexpectedly accepted {mutation}"
            );
        }
        for sequence in ["", "01", "+1", "-1", "18446744073709551616"] {
            assert!(
                !Baseline {
                    epoch: "e".into(),
                    sequence: sequence.into()
                }
                .valid()
            );
        }
        assert!(
            Baseline {
                epoch: "e".into(),
                sequence: u64::MAX.to_string()
            }
            .valid()
        );
    }

    #[test]
    fn identifiers_hashes_and_epochs_are_bounded() {
        let mut query = Query::Consumed {
            baseline: Baseline {
                epoch: "e".into(),
                sequence: "0".into(),
            },
            request_id: "original_request-1".into(),
            text_hash: "ab".repeat(32),
        };
        assert!(query.valid());
        let Query::Consumed {
            baseline,
            request_id,
            text_hash,
        } = &mut query
        else {
            unreachable!()
        };
        for invalid in ["", "x/y", &"x".repeat(65)] {
            assert!(!crate::agent_session::valid_request_id(invalid));
        }
        *request_id = "r".into();
        *text_hash = "A".repeat(64);
        assert!(
            !Query::Consumed {
                baseline: baseline.clone(),
                request_id: request_id.clone(),
                text_hash: text_hash.clone()
            }
            .valid()
        );
        for epoch in ["".to_string(), "a\0b".to_string(), "x".repeat(257)] {
            assert!(
                !Baseline {
                    epoch,
                    sequence: "0".into()
                }
                .valid()
            );
        }
    }
}
