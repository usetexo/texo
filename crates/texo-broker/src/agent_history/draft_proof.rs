//! Bounded reply from the same authoritative journal/cache as read_runtime.
//! Never use task summaries, transport receipts, local echo, or relay frames.
use super::{HistoryCache, kind, seq};
use anyhow::{Context, Result, ensure};
use texo_proto::runtime_draft_proof::{Baseline, MAX_TEXT_BYTES, Proof, Query};
use sha2::{Digest, Sha256};
use std::path::Path;

impl HistoryCache {
    pub fn draft_proof(
        &self,
        path: &Path,
        query: &Query,
    ) -> Result<Option<(Baseline, Option<Proof>)>> {
        ensure!(
            !self.observations,
            "pruned observations cannot prove original input"
        );
        ensure!(query.valid(), "invalid original input proof query");
        let entry = match self.journal(path) {
            Ok(entry) => entry,
            Err(error)
                if error
                    .downcast_ref::<std::io::Error>()
                    .is_some_and(|e| e.kind() == std::io::ErrorKind::NotFound) =>
            {
                return Ok(None);
            }
            Err(error) => return Err(error),
        };
        let stored = entry
            .lock()
            .map_err(|_| anyhow::anyhow!("history journal lock"))?;
        let journal = stored.as_ref().context("missing journal")?;
        let projection = &journal.projection;
        let current = Baseline {
            epoch: journal.epoch.clone(),
            sequence: projection.sequence.to_string(),
        };
        // The existing epoch sidecar is read by the normal cache. A malformed
        // pre-existing sidecar must not turn this scalar endpoint unbounded.
        ensure!(current.valid(), "invalid original journal epoch");
        let mut proof = None;
        if let Query::Consumed {
            baseline,
            request_id,
            text_hash,
        } = query
        {
            let after = baseline
                .sequence_number()
                .context("invalid original sequence")?;
            if baseline.epoch == journal.epoch && after <= projection.sequence {
                // The normal cache retains every original user row. Count over
                // the entire journal, not only the selected ten-turn page or
                // last-ID task index. Borrow values; never clone tool bodies.
                let mut matching = projection
                    .user_turns
                    .iter()
                    .filter_map(|n| projection.rows.get(n))
                    .filter(|row| {
                        kind(row) == "user_message"
                            && row["request_id"].as_str() == Some(request_id.as_str())
                    });
                if let Some(event) = matching.next().filter(|_| matching.next().is_none()) {
                    let plain = ["images", "files", "attachments"].iter().all(|key| {
                        event
                            .get(*key)
                            .is_none_or(|v| v.as_array().is_some_and(Vec::is_empty))
                    });
                    if let Some(text) = event["text"]
                        .as_str()
                        .filter(|text| plain && text.len() <= MAX_TEXT_BYTES && seq(event) > after)
                    {
                        let actual = format!("{:x}", Sha256::digest(text.as_bytes()));
                        if &actual == text_hash {
                            proof = Some(Proof {
                                epoch: journal.epoch.clone(),
                                sequence: seq(event).to_string(),
                                request_id: request_id.clone(),
                                text_hash: actual,
                            });
                        }
                    }
                }
            }
        }
        Ok(Some((current, proof)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{Value, json};
    use std::io::Write;

    fn append(path: &Path, rows: &[Value]) {
        let mut out = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .unwrap();
        for row in rows {
            writeln!(out, "{row}").unwrap();
        }
    }
    fn baseline(cache: &HistoryCache, path: &Path) -> Baseline {
        cache
            .draft_proof(path, &Query::Baseline {})
            .unwrap()
            .unwrap()
            .0
    }
    fn query(baseline: Baseline, id: &str, text: &str) -> Query {
        Query::Consumed {
            baseline,
            request_id: id.into(),
            text_hash: format!("{:x}", Sha256::digest(text.as_bytes())),
        }
    }
    fn proves(cache: &HistoryCache, path: &Path, query: &Query) -> bool {
        cache.draft_proof(path, query).unwrap().unwrap().1.is_some()
    }

    #[test]
    fn ten_megabyte_turn_retains_full_history_but_proof_reply_is_scalar() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("events.jsonl");
        append(&path, &[json!({"seq":1,"type":"session_started"})]);
        let cache = HistoryCache::default();
        let original = baseline(&cache, &path);
        let text = "  exact e\u{301} 中文\n ";
        append(
            &path,
            &[
                json!({"seq":2,"type":"user_message","request_id":"original","text":text}),
                json!({"seq":3,"type":"tool_completed","call_id":"large","output":"x".repeat(11*1024*1024)}),
                json!({"seq":4,"type":"turn_completed"}),
            ],
        );
        let bytes = std::fs::read(&path).unwrap();
        let result = cache
            .draft_proof(&path, &query(original, "original", text))
            .unwrap()
            .unwrap();
        assert_eq!(result.1.as_ref().unwrap().sequence, "2");
        assert!(serde_json::to_vec(&result).unwrap().len() < 1024);
        let page = cache.read(&path, None, None, None).unwrap();
        assert_eq!(
            page["events"][1]["output"].as_str().unwrap().len(),
            11 * 1024 * 1024
        );
        assert!(serde_json::to_vec(&page).unwrap().len() > 10 * 1024 * 1024);
        assert_eq!(std::fs::read(&path).unwrap(), bytes);
        assert!(!temp.path().join("agent-requests.sqlite3").exists());
    }

    #[test]
    fn unicode_hash_baseline_and_request_id_must_match_exactly() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("events.jsonl");
        append(&path, &[]);
        let cache = HistoryCache::default();
        let before = baseline(&cache, &path);
        let text = " e\u{301}\n";
        append(
            &path,
            &[json!({"seq":1,"type":"user_message","request_id":"right","text":text})],
        );
        assert!(proves(&cache, &path, &query(before.clone(), "right", text)));
        for wrong in [
            query(before.clone(), "other", text),
            query(before.clone(), "right", "é\n"),
            query(
                Baseline {
                    epoch: "other".into(),
                    ..before.clone()
                },
                "right",
                text,
            ),
            query(
                Baseline {
                    sequence: "2".into(),
                    ..before.clone()
                },
                "right",
                text,
            ),
            query(baseline(&cache, &path), "right", text),
        ] {
            assert!(!proves(&cache, &path, &wrong));
        }
    }

    #[test]
    fn duplicate_original_id_outside_current_page_never_proves_consumption() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("events.jsonl");
        append(&path, &[]);
        let cache = HistoryCache::default();
        let before = baseline(&cache, &path);
        append(
            &path,
            &[json!({"seq":1,"type":"user_message","request_id":"duplicate","text":"same"})],
        );
        for n in 2..40 {
            append(
                &path,
                &[
                    json!({"seq":n,"type":"user_message","request_id":format!("other-{n}"),"text":"later"}),
                ],
            );
        }
        append(
            &path,
            &[json!({"seq":40,"type":"user_message","request_id":"duplicate","text":"same"})],
        );
        let page = cache.read(&path, None, None, None).unwrap();
        assert_eq!(
            page["events"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|e| e["request_id"] == "duplicate")
                .count(),
            1
        );
        assert!(!proves(&cache, &path, &query(before, "duplicate", "same")));
    }

    #[test]
    fn attachments_invalid_payload_and_other_event_types_are_not_proof() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("events.jsonl");
        append(&path, &[]);
        let cache = HistoryCache::default();
        let before = baseline(&cache, &path);
        let mut rows = Vec::new();
        for field in ["images", "files", "attachments"] {
            for value in [json!(["reference"]), Value::Null, json!({})] {
                let n = rows.len() + 1;
                let mut row = json!({"seq":n,"type":"user_message","request_id":format!("r-{n}"),"text":"plain"});
                row[field] = value;
                rows.push(row);
            }
        }
        rows.push(json!({"seq":10,"type":"agent_message","request_id":"r-10","text":"plain"}));
        rows.push(json!({"seq":11,"type":"assistant_message","request_id":"r-11","text":"plain"}));
        rows.push(json!({"seq":12,"type":"user_message","request_id":"r-12","text":null}));
        rows.push(json!({"seq":13,"type":"user_message","request_id":"r-13","text":"x".repeat(MAX_TEXT_BYTES+1)}));
        rows.push(json!({"seq":14,"type":"user_message","request_id":"r-14","text":"plain","images":[],"files":[],"attachments":[]}));
        append(&path, &rows);
        let oversized = "x".repeat(MAX_TEXT_BYTES + 1);
        for n in 1..=13 {
            assert!(!proves(
                &cache,
                &path,
                &query(
                    before.clone(),
                    &format!("r-{n}"),
                    if n == 13 { &oversized } else { "plain" }
                )
            ));
        }
        assert!(proves(&cache, &path, &query(before, "r-14", "plain")));
    }

    #[test]
    fn incomplete_lines_do_not_count_and_corruption_is_not_a_negative_receipt() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("events.jsonl");
        append(&path, &[]);
        let cache = HistoryCache::default();
        let before = baseline(&cache, &path);
        let line = json!({"seq":1,"type":"user_message","request_id":"pending","text":"plain"})
            .to_string();
        std::fs::write(&path, &line).unwrap();
        assert!(!proves(
            &cache,
            &path,
            &query(before.clone(), "pending", "plain")
        ));
        std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(b"\n")
            .unwrap();
        assert!(proves(&cache, &path, &query(before, "pending", "plain")));
        std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(b"not-json\n")
            .unwrap();
        assert!(cache.draft_proof(&path, &Query::Baseline {}).is_err());
    }

    #[test]
    fn missing_replacement_and_pruned_cache_are_distinct() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("events.jsonl");
        let cache = HistoryCache::default();
        assert_eq!(cache.draft_proof(&path, &Query::Baseline {}).unwrap(), None);
        assert_eq!(std::fs::read_dir(temp.path()).unwrap().count(), 0);
        append(&path, &[]);
        let before = baseline(&cache, &path);
        assert_eq!(before.sequence, "0");
        append(
            &path,
            &[json!({"seq":1,"type":"user_message","request_id":"r","text":"plain"})],
        );
        assert!(proves(&cache, &path, &query(before.clone(), "r", "plain")));
        let replacement = temp.path().join("replacement");
        append(
            &replacement,
            &[json!({"seq":1,"type":"user_message","request_id":"r","text":"plain"})],
        );
        std::fs::rename(replacement, &path).unwrap();
        assert!(!proves(&cache, &path, &query(before, "r", "plain")));
        assert!(
            HistoryCache::observations()
                .draft_proof(&path, &Query::Baseline {})
                .is_err()
        );
        append(
            &path,
            &[json!({"seq":1,"type":"user_message","request_id":"rollback","text":"plain"})],
        );
        assert!(cache.draft_proof(&path, &Query::Baseline {}).is_err());
    }

    #[test]
    fn oversized_saved_epoch_cannot_expand_the_scalar_reply() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("events.jsonl");
        append(&path, &[json!({"seq":1,"type":"session_started"})]);
        baseline(&HistoryCache::default(), &path);
        let sidecar = path.with_extension("panel-epoch.json");
        let mut saved: Value = serde_json::from_slice(&std::fs::read(&sidecar).unwrap()).unwrap();
        saved["epoch"] = json!("x".repeat(10 * 1024 * 1024));
        std::fs::write(&sidecar, serde_json::to_vec(&saved).unwrap()).unwrap();
        assert!(
            HistoryCache::default()
                .draft_proof(&path, &Query::Baseline {})
                .is_err()
        );
    }
}
