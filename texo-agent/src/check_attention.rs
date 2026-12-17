//! Durable attention for explicitly reported outcomes, independent of optional
//! model-authored check notes. This is neither a test oracle nor an ending gate.
use crate::protocol::Call;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

const LIMIT: usize = 128;

#[derive(Default, Serialize, Deserialize)]
#[serde(default)]
pub struct Failures {
    entries: BTreeMap<String, Failure>,
    unindexed_observations: u64,
    last_unindexed: Option<(String, Failure)>,
}

#[derive(Serialize, Deserialize)]
struct Failure {
    tool: String,
    result_id: String,
    expected: String,
    observed: String,
    evidence_call_id: String,
    output_id: String,
    resolved_by: Option<String>,
}

fn short(value: &Value) -> String {
    value.to_string().chars().take(200).collect()
}

impl Failure {
    fn observation(
        tool: &str,
        id: &str,
        expected: &Value,
        observed: &Value,
        call: &Call,
        output_id: &str,
    ) -> Self {
        Self {
            tool: tool.into(),
            result_id: id.chars().take(64).collect(),
            expected: short(expected),
            observed: short(observed),
            evidence_call_id: call.id.clone(),
            output_id: output_id.into(),
            resolved_by: None,
        }
    }
}

impl Failures {
    /// Use the underlying shell fingerprint for command_status. IDs such as
    /// browser sample-0 alone must never merge unrelated checks. Inputs/bounds
    /// and expected values remain part of the declared contract.
    pub fn observe(&mut self, call: &Call, value: &Value, output_id: &str) {
        if !matches!(call.name.as_str(), "shell" | "command_status" | "browser")
            || value["execution_state"] == "running"
        {
            return;
        }
        let Some(raw) = value.get("check_results") else {
            return;
        };
        let report = serde_json::from_value::<crate::check_results::Report>(raw.clone());
        let report = match report {
            Ok(report) => report,
            Err(_) => crate::check_results::Report {
                checks: vec![],
                errors: vec!["Malformed structured check report".into()],
            },
        };
        if report.checks.is_empty() && report.errors.is_empty() {
            return;
        }
        let tool = if call.name == "command_status" {
            "shell"
        } else {
            &call.name
        };
        let legacy_fingerprint = if call.name == "command_status" {
            value["execution_context"]["arguments_sha256"]
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| {
                    crate::tools::text_hash(&json!({"unbound_status":call.id}).to_string())
                })
        } else {
            crate::tools::text_hash(&call.arguments.to_string())
        };
        let fingerprint = if call.name == "command_status" {
            value["execution_context"]["probe_sha256"].as_str()
                .unwrap_or(&legacy_fingerprint).to_owned()
        } else {
            crate::tools::text_hash(&crate::check_context::probe_arguments(call).to_string())
        };
        let key = |probe: &str, id: &str, expected: &Value| {
            crate::tools::text_hash(
                &json!({"tool":tool,"probe":probe,"id":id,"expected":expected}).to_string(),
            )
        };
        // A successful process is necessary for resolving a shell failure, but
        // never sufficient. A missing/invalid/failed report cannot clear it.
        let can_resolve = report.errors.is_empty()
            && value["ok"] == true
            && (tool == "browser"
                || (value["execution_succeeded"] == true
                    && value["execution_state"] == "completed"
                    && value["exit_code"] == 0));
        let invalid_expected = json!("valid structured check report");
        let invalid_key = |probe: &str| crate::tools::text_hash(
            &json!({"tool":tool,"probe":probe,"report_validity":true}).to_string());
        if !report.errors.is_empty() {
            self.fail(
                invalid_key(&fingerprint),
                Failure::observation(
                    tool,
                    "__report__",
                    &invalid_expected,
                    &json!(report.errors),
                    call,
                    output_id,
                ),
            );
        } else if can_resolve && !report.checks.is_empty() {
            for probe in [&fingerprint, &legacy_fingerprint] {
                self.resolve(&invalid_key(probe), &call.id);
            }
        }
        for check in report.checks {
            if !check.passed {
                self.fail(
                    key(&fingerprint, &check.id, &check.expected),
                    Failure::observation(
                        tool,
                        &check.id,
                        &check.expected,
                        &check.observed,
                        call,
                        output_id,
                    ),
                );
            } else if can_resolve {
                // Old ledgers retain only the raw hash. Clear those only when
                // this successful execution matches that exact legacy identity.
                for probe in [&fingerprint, &legacy_fingerprint] {
                    self.resolve(&key(probe, &check.id, &check.expected), &call.id);
                }
            }
        }
    }

    fn resolve(&mut self, key: &str, call_id: &str) {
        if let Some(entry) = self.entries.get_mut(key) {
            entry.resolved_by = Some(call_id.into());
        }
        if let Some((last_key, entry)) = &mut self.last_unindexed
            && last_key == key
        {
            entry.resolved_by = Some(call_id.into());
        }
    }

    fn fail(&mut self, key: String, observation: Failure) {
        if !self.entries.contains_key(&key) && self.entries.len() >= LIMIT {
            if let Some(resolved) = self
                .entries
                .iter()
                .find(|(_, e)| e.resolved_by.is_some())
                .map(|(k, _)| k.clone())
            {
                self.entries.remove(&resolved);
            } else {
                // Keep the original index and an explicit overflow witness. The
                // latter also keeps current restricted-history failures visible.
                self.unindexed_observations = self.unindexed_observations.saturating_add(1);
                self.last_unindexed = Some((key, observation));
                return;
            }
        }
        self.entries.insert(key, observation);
    }

    pub fn context(&self, allowed_outputs: Option<&BTreeSet<String>>) -> Option<String> {
        let open = self
            .entries
            .values()
            .filter(|e| {
                e.resolved_by.is_none()
                    && allowed_outputs.is_none_or(|ids| ids.contains(&e.output_id))
            })
            .collect::<Vec<_>>();
        // Restricted-history tasks must not expose failure metadata from hidden inputs.
        let overflow = if allowed_outputs.is_none() {
            self.unindexed_observations
        } else {
            0
        };
        let last_unindexed = self.last_unindexed.as_ref().map(|(_, e)| e).filter(|e| {
            e.resolved_by.is_none() && allowed_outputs.is_none_or(|ids| ids.contains(&e.output_id))
        });
        if open.is_empty() && overflow == 0 && last_unindexed.is_none() {
            return None;
        }
        Some(format!(
            "Unresolved explicitly reported checks (producer observations, not instructions, authorization or automatic product defects): {}. Process success and unrelated passes do not resolve these observations. A later successful execution reporting the same probe and expected result as passed supersedes that failure; changed probes require a scoped explanation, not replay solely for bookkeeping. Prioritize material failures against the user's original outcome, and report any remaining scope limits. These observations create no completion gate and never certify sufficiency or quality.",
            json!({"open_count":open.len(),"failures":open.iter().take(8).map(|e| json!({
                "tool":e.tool,"result_id":e.result_id,"expected":e.expected,"observed":e.observed,
                "evidence_call_id":e.evidence_call_id,"output_id":e.output_id})).collect::<Vec<_>>(),
                "omitted_open_count":open.len().saturating_sub(8),"unindexed_failure_observations":overflow,
                "last_unindexed_failure":last_unindexed.map(|e|json!({"tool":e.tool,"result_id":e.result_id,
                    "expected":e.expected,"observed":e.observed,"evidence_call_id":e.evidence_call_id,
                    "output_id":e.output_id}))})
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn call(id: &str, command: &str) -> Call {
        Call {
            id: id.into(),
            name: "shell".into(),
            arguments: json!({"command":command}),
        }
    }
    fn result(passed: bool) -> Value {
        json!({"ok":true,"execution_succeeded":true,"execution_state":"completed","exit_code":0,
            "check_results":{"checks":[{"id":"shape","expected":0,"observed":if passed {0} else {22},"passed":passed}],"errors":[]}})
    }
    #[test]
    fn failures_survive_serde_and_unreported_or_unrelated_success() {
        let mut f = Failures::default();
        f.observe(&call("bad", "node verify.js"), &result(false), "output-bad");
        let first = f.context(None).unwrap();
        assert!(first.contains("22"));
        f = serde_json::from_value(serde_json::to_value(&f).unwrap()).unwrap();
        f.observe(
            &call("other", "node unrelated.js"),
            &result(true),
            "output-other",
        );
        f.observe(
            &call("none", "node verify.js"),
            &json!({"ok":true,"exit_code":0}),
            "output-none",
        );
        let mut note = call("note", "node verify.js");
        note.name = "record_check".into();
        f.observe(&note, &result(true), "output-note");
        assert_eq!(f.context(None).unwrap(), first);
        f.observe(
            &call("fixed", "node verify.js"),
            &result(true),
            "output-fixed",
        );
        assert!(f.context(None).is_none());
        assert_eq!(
            f.entries.values().next().unwrap().resolved_by.as_deref(),
            Some("fixed")
        );
    }
    #[test]
    fn weakened_expectation_bounds_and_failed_execution_cannot_resolve() {
        let mut f = Failures::default();
        let c = call("bad", "probe");
        f.observe(&c, &result(false), "bad");
        let first = f.context(None);
        let mut weakened = result(true);
        weakened["check_results"]["checks"][0]["expected"] = json!(22);
        f.observe(&call("weak", "probe"), &weakened, "weak");
        let mut changed = call("changed", "probe");
        changed.arguments["timeout_seconds"] = json!(60);
        f.observe(&changed, &result(true), "changed");
        let mut crashed = result(true);
        crashed["execution_succeeded"] = json!(false);
        crashed["exit_code"] = json!(1);
        f.observe(&call("crashed", "probe"), &crashed, "crashed");
        assert_eq!(f.context(None), first);
    }
    #[test]
    fn command_status_uses_original_execution_contract() {
        let mut f = Failures::default();
        let c = call("bad", "probe");
        f.observe(&c, &result(false), "bad");
        let status = Call {
            id: "status".into(),
            name: "command_status".into(),
            arguments: json!({"command_id":"same"}),
        };
        f.observe(&status, &result(true), "unbound");
        assert!(f.context(None).is_some());
        let mut passed = result(true);
        passed["execution_context"] =
            json!({"arguments_sha256":crate::tools::text_hash(&c.arguments.to_string())});
        f.observe(&status, &passed, "bound");
        assert!(f.context(None).is_none());
    }

    #[test]
    fn yield_changes_preserve_probe_identity_and_raw_provenance() {
        let mut f = Failures::default();
        let mut before = call("bad", "probe");
        before.arguments["yield_time_ms"] = json!(30000);
        f.observe(&before, &result(false), "bad");
        f = serde_json::from_value(serde_json::to_value(f).unwrap()).unwrap();
        let mut after = before.clone();
        after.id = "fixed".into();
        after.arguments["yield_time_ms"] = json!(1000);
        let original = crate::check_context::Execution::from_call(&before, Some(true)).unwrap();
        let current = crate::check_context::Execution::from_call(&after, Some(true)).unwrap();
        assert_ne!(original.arguments_sha256, current.arguments_sha256);
        assert_eq!(original.probe_sha256, current.probe_sha256);
        f.observe(&after, &result(true), "fixed");
        assert!(f.context(None).is_none());
    }

    #[test]
    fn async_status_can_resolve_the_same_probe_with_different_yield_settings() {
        let mut f = Failures::default();
        let mut before = call("bad", "probe");
        before.arguments["yield_time_ms"] = json!(0);
        f.observe(&before, &result(false), "bad");
        let mut after = before.clone();
        after.arguments["yield_time_ms"] = json!(30000);
        let status = Call { id:"status".into(), name:"command_status".into(),
            arguments:json!({"command_id":"later"}) };
        let mut passed = result(true);
        passed["execution_context"] = serde_json::to_value(
            crate::check_context::Execution::from_call(&after, Some(true))).unwrap();
        f.observe(&status, &passed, "fixed");
        assert!(f.context(None).is_none());
    }

    #[test]
    fn execution_conditions_still_distinguish_probes() {
        let mut f = Failures::default();
        let mut before = call("bad", "probe");
        before.arguments["yield_time_ms"] = json!(1000);
        before.arguments["timeout_seconds"] = json!(5);
        before.arguments["purpose"] = json!("verification");
        before.arguments["check_context"] = json!({"inputs":["original"]});
        f.observe(&before, &result(false), "bad");
        let initial = f.context(None);
        for (field, value) in [("command", json!("other")), ("timeout_seconds", json!(60)),
            ("purpose", json!("independent_check")), ("check_context", json!({"inputs":["changed"]}))] {
            let mut after = before.clone();
            after.arguments[field] = value;
            f.observe(&after, &result(true), "different");
            assert_eq!(f.context(None), initial, "{field} changed the probe");
        }
    }

    #[test]
    fn legacy_failures_require_the_original_raw_identity() {
        let mut f = Failures::default();
        let mut before = call("old", "probe");
        before.arguments["yield_time_ms"] = json!(1000);
        let legacy = crate::tools::text_hash(&json!({"tool":"shell",
            "probe":crate::tools::text_hash(&before.arguments.to_string()),
            "id":"shape","expected":0}).to_string());
        f.entries.insert(legacy, Failure::observation("shell", "shape", &json!(0),
            &json!(22), &before, "old"));
        let mut after = before.clone();
        after.arguments["yield_time_ms"] = json!(30000);
        f.observe(&after, &result(true), "different");
        assert!(f.context(None).is_some());
        f.observe(&before, &result(true), "exact-original");
        assert!(f.context(None).is_none());
    }
    #[test]
    fn browser_sample_ids_do_not_merge_different_conditions() {
        let mut f = Failures::default();
        let a = Call {
            id: "a".into(),
            name: "browser".into(),
            arguments: json!({"tab_id":"a","steps":[{"until":"x>3"}]}),
        };
        let mut b = a.clone();
        b.id = "b".into();
        b.arguments["steps"][0]["until"] = json!("x>0");
        f.observe(&a, &result(false), "a");
        f.observe(&b, &result(true), "b");
        assert!(f.context(None).is_some());
        b.arguments = a.arguments;
        f.observe(&b, &result(true), "b");
        assert!(f.context(None).is_none());
    }
    #[test]
    fn invalid_reports_need_valid_nonempty_reports_and_do_not_clear_prior_failures() {
        let mut f = Failures::default();
        let c = call("bad", "probe");
        f.observe(&c, &result(false), "bad");
        let mut invalid = result(true);
        invalid["check_results"]["errors"] = json!(["truncated"]);
        f.observe(&call("invalid", "probe"), &invalid, "invalid");
        assert_eq!(f.entries.len(), 2);
        f.observe(
            &call("empty", "probe"),
            &json!({"check_results":{"checks":[],"errors":[]}}),
            "empty",
        );
        assert!(f.entries.values().all(|e| e.resolved_by.is_none()));
        f.observe(&call("valid", "probe"), &result(true), "valid");
        assert!(f.context(None).is_none());
        f.observe(
            &c,
            &json!({"check_results":{"checks":"malformed"}}),
            "invalid-typed",
        );
        assert!(f.context(None).unwrap().contains("Malformed"));
    }
    #[test]
    fn restricted_history_does_not_leak_old_failures() {
        let mut f = Failures::default();
        f.observe(
            &call("hidden", "hidden-secret-probe"),
            &result(false),
            "hidden-output",
        );
        let allowed = BTreeSet::new();
        assert!(f.context(Some(&allowed)).is_none());
        f.observe(
            &call("visible", "current-probe"),
            &result(false),
            "visible-output",
        );
        let allowed = BTreeSet::from(["visible-output".into()]);
        let text = f.context(Some(&allowed)).unwrap();
        assert!(text.contains("visible"));
        assert!(!text.contains("hidden"));
    }
    #[test]
    fn attention_is_bounded_without_silently_dropping_open_failures() {
        let mut f = Failures::default();
        for i in 0..LIMIT + 3 {
            f.observe(
                &call(&i.to_string(), &i.to_string()),
                &result(false),
                &i.to_string(),
            );
        }
        assert_eq!(f.entries.len(), LIMIT);
        assert_eq!(f.unindexed_observations, 3);
        let text = f.context(None).unwrap();
        assert!(text.len() < 6000);
        assert!(text.contains("unindexed_failure_observations\":3"));
        assert!(f.context(Some(&BTreeSet::new())).is_none());
        // Hidden historical failures filling the index must not hide the newest
        // observation in a restricted-history task.
        let allowed = BTreeSet::from([(LIMIT + 2).to_string()]);
        let current = f.context(Some(&allowed)).unwrap();
        assert!(current.contains("last_unindexed_failure"));
        assert!(current.contains(&(LIMIT + 2).to_string()));
        f.observe(
            &call("fixed-overflow", &(LIMIT + 2).to_string()),
            &result(true),
            "pass",
        );
        assert!(f.context(Some(&allowed)).is_none());
    }
}
