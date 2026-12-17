//! Foreground reconciliation of durable work. These are model assessments,
//! linked to runtime task versions and observations, never quality certificates.
use crate::{jobs, protocol::Message};
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{collections::BTreeMap, path::Path};

pub fn definition() -> Value {
    json!({"type":"function","function":{
        "name":"task_reconcile",
        "description":"Reconcile one durable worker before testing the assembled product or delivering. integrated: worker completed, expected outputs exist, and foreground inspected/integrated the actual files. superseded: worker is quiescent and foreground independently replaced its work. Both require evidence_call_id from a successful foreground read_file/file_info/shell/browser observation, not a worker summary. background: only when the user requested a background launch or this task is optional to the requested delivery; explain that basis. blocked: a concrete failed/interrupted/waiting dependency; permits an honest partial report, never passing acceptance. A running required worker is unfinished work, not a blocker. New task prompts invalidate prior reconciliation. Does not stop workers or certify correctness.",
        "parameters":{"type":"object","additionalProperties":false,"properties":{
            "task_id":{"type":"string"},
            "resolution":{"type":"string","enum":["integrated","superseded","background","blocked"]},
            "reason":{"type":"string","minLength":1,"maxLength":1000},
            "evidence_call_id":{"type":"string","minLength":1,"maxLength":256}},
            "required":["task_id","resolution","reason"]}}})
}

#[derive(Default, Serialize, Deserialize)]
pub struct Ledger(BTreeMap<String, Assessment>);

#[derive(Serialize, Deserialize)]
struct Assessment {
    generation: u64,
    updated_at_ms: u64,
    resolution: String,
    reason: String,
    evidence: Option<Value>,
}

fn outputs(root: &Path, task: &jobs::Status) -> Result<()> {
    for path in &task.expected_outputs {
        let resolved = crate::tools::resolve(root, path, false)
            .with_context(|| format!("Missing required worker output {path}"))?;
        let meta = std::fs::metadata(resolved)?;
        if !meta.is_file() || meta.len() == 0 {
            bail!("Required worker output {path} must be a nonempty file");
        }
    }
    Ok(())
}

impl Ledger {
    pub fn reconcile(
        &mut self,
        session: &Path,
        root: &Path,
        args: &Value,
        history: &[Message],
    ) -> Result<Value> {
        crate::tool_schema::validate(&definition()["function"]["parameters"], args)?;
        let task = jobs::status(session, args["task_id"].as_str().unwrap())?;
        let resolution = args["resolution"].as_str().unwrap();
        let reason = args["reason"].as_str().unwrap().trim();
        if reason.is_empty() {
            bail!("A scoped reconciliation reason is required");
        }
        let active = matches!(task.state.as_str(), "starting" | "running" | "waiting");
        if matches!(resolution, "integrated" | "superseded") && active {
            bail!(
                "Required worker is still {}; await it or stop it before integrating/replacing its output",
                task.state
            );
        }
        if resolution == "integrated" && task.outcome.as_deref() != Some("turn_completed") {
            bail!(
                "Worker did not complete successfully; inspect its error, recover it or independently replace the missing work"
            );
        }
        if resolution == "blocked" && matches!(task.state.as_str(), "starting" | "running") {
            bail!(
                "A running required dependency is unfinished work, not a blocker; await it or continue independent implementation"
            );
        }
        let evidence = if matches!(resolution, "integrated" | "superseded") {
            outputs(root, &task)?;
            let id = args["evidence_call_id"]
                .as_str()
                .context("Foreground integration evidence is required")?;
            let (index, result) = history
                .iter()
                .enumerate()
                .rev()
                .find(|(_, m)| m.role == "tool" && m.call_id.as_deref() == Some(id))
                .context("No completed foreground observation with this call ID")?;
            let call = history[..index]
                .iter()
                .rev()
                .flat_map(|m| m.calls.iter().rev())
                .find(|c| c.id == id)
                .context("Missing evidence action")?;
            let value: Value = serde_json::from_str(&result.text)?;
            if !matches!(
                call.name.as_str(),
                "read_file" | "file_info" | "shell" | "browser"
            ) || value["ok"] != true
                || value["exit_code"].as_i64().is_some_and(|c| c != 0)
            {
                bail!(
                    "Integration evidence must be a successful foreground artifact observation, not task status, notes or failed checks"
                );
            }
            Some(
                json!({"call_id":id,"tool":call.name,"result_sha256":crate::tools::text_hash(&result.text)}),
            )
        } else {
            None
        };
        let assessment = Assessment {
            generation: task.generation,
            updated_at_ms: task.updated_at_ms,
            resolution: resolution.into(),
            reason: reason.into(),
            evidence,
        };
        let result = json!({"ok":true,"task_id":task.id,"assessment":assessment,
            "runtime_verified":"task version, required output existence and observation provenance only; not integration correctness or user authorization"});
        self.0.insert(task.id, assessment);
        Ok(result)
    }

    /// Never use the bounded model preview as the dependency inventory.
    pub fn unresolved(&self, session: &Path, root: &Path) -> Result<Vec<Value>> {
        let tasks = jobs::list(session)?;
        let mut pending = vec![];
        for value in tasks["tasks"].as_array().context("Invalid task list")? {
            let task: jobs::Status = serde_json::from_value(value.clone())?;
            let assessment = self.0.get(&task.id).filter(|a| {
                a.generation == task.generation
                    && (a.resolution == "background" || a.updated_at_ms == task.updated_at_ms)
            });
            let resolved = assessment.is_some_and(|a| {
                a.resolution != "blocked"
                    && (a.resolution == "background" || outputs(root, &task).is_ok())
            });
            if !resolved {
                pending.push(
                    json!({"task_id":task.id,"state":task.state,"outcome":task.outcome,"generation":task.generation,
                    "error":task.error,"expected_outputs":task.expected_outputs,
                    "reconciliation":assessment.map(|a| &a.resolution),
                    "reason":assessment.map(|a| &a.reason)}),
                );
            }
        }
        Ok(pending)
    }

    pub fn all_blocked(&self, unresolved: &[Value]) -> bool {
        !unresolved.is_empty() && unresolved.iter().all(|t| t["reconciliation"] == "blocked")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::Call;

    fn fixture(root: &Path, state: &str, outcome: Option<&str>, generation: u64) -> String {
        let id = format!("task-{:032x}", 1);
        let dir = root.join("tasks").join(&id);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("status.json"), json!({"id":id,"state":state,"outcome":outcome,
            "prompt":"implement real module","pending":null,"last_message":"looks done",
            "pid":null,"generation":generation,"updated_at_ms":generation,
            "expected_outputs":["real.js"],"error":if outcome==Some("turn_failed"){Some("image input unsupported")}else{None}}).to_string()).unwrap();
        id
    }

    fn evidence(ok: bool) -> Vec<Message> {
        let call = Call {
            id: "observed".into(),
            name: "read_file".into(),
            arguments: json!({"path":"entry.js"}),
        };
        vec![
            Message {
                calls: vec![call.clone()],
                ..Message::text("assistant", "")
            },
            Message::result(
                &call,
                json!({"ok":ok,"text":"entry imports real module"}).to_string(),
            ),
        ]
    }

    #[test]
    fn successful_worker_is_not_automatically_integrated_and_missing_outputs_fail() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap();
        let id = fixture(dir.as_path(), "idle", Some("turn_completed"), 1);
        let mut ledger = Ledger::default();
        assert_eq!(
            ledger
                .unresolved(dir.as_path(), dir.as_path())
                .unwrap()
                .len(),
            1
        );
        let args = json!({"task_id":id,"resolution":"integrated","reason":"checked entry imports real.js","evidence_call_id":"observed"});
        assert!(
            ledger
                .reconcile(dir.as_path(), dir.as_path(), &args, &evidence(true))
                .is_err()
        );
        std::fs::write(dir.as_path().join("real.js"), "export const real = true;").unwrap();
        assert!(
            ledger
                .reconcile(dir.as_path(), dir.as_path(), &args, &evidence(false))
                .is_err()
        );
        ledger
            .reconcile(dir.as_path(), dir.as_path(), &args, &evidence(true))
            .unwrap();
        assert!(
            ledger
                .unresolved(dir.as_path(), dir.as_path())
                .unwrap()
                .is_empty()
        );
        std::fs::remove_file(dir.as_path().join("real.js")).unwrap();
        assert_eq!(
            ledger
                .unresolved(dir.as_path(), dir.as_path())
                .unwrap()
                .len(),
            1
        );
    }

    #[test]
    fn running_dependency_cannot_be_integrated_replaced_or_called_blocked() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap();
        let id = fixture(dir.as_path(), "running", None, 1);
        let mut ledger = Ledger::default();
        for resolution in ["integrated", "superseded", "blocked"] {
            assert!(
                ledger
                    .reconcile(
                        dir.as_path(),
                        dir.as_path(),
                        &json!({"task_id":id,
                "resolution":resolution,"reason":"attempt","evidence_call_id":"observed"}),
                        &evidence(true)
                    )
                    .is_err()
            );
        }
        ledger
            .reconcile(
                dir.as_path(),
                dir.as_path(),
                &json!({"task_id":id,"resolution":"background",
            "reason":"User explicitly requested only a background launch"}),
                &[],
            )
            .unwrap();
        assert!(
            ledger
                .unresolved(dir.as_path(), dir.as_path())
                .unwrap()
                .is_empty()
        );
        fixture(dir.as_path(), "running", None, 2);
        assert_eq!(
            ledger
                .unresolved(dir.as_path(), dir.as_path())
                .unwrap()
                .len(),
            1
        );
    }

    #[test]
    fn failed_worker_retains_error_and_only_allows_partial_delivery_when_blocked() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap();
        let id = fixture(dir.as_path(), "idle", Some("turn_failed"), 1);
        std::fs::write(dir.as_path().join("real.js"), "partial").unwrap();
        let mut ledger = Ledger::default();
        assert!(
            ledger
                .reconcile(
                    dir.as_path(),
                    dir.as_path(),
                    &json!({"task_id":id,
            "resolution":"integrated","reason":"worker said done","evidence_call_id":"observed"}),
                    &evidence(true)
                )
                .is_err()
        );
        ledger
            .reconcile(
                dir.as_path(),
                dir.as_path(),
                &json!({"task_id":id,"resolution":"blocked",
            "reason":"The selected model rejects image input"}),
                &[],
            )
            .unwrap();
        let unresolved = ledger.unresolved(dir.as_path(), dir.as_path()).unwrap();
        assert_eq!(unresolved[0]["error"], "image input unsupported");
        assert!(ledger.all_blocked(&unresolved));
        let restored: Ledger =
            serde_json::from_str(&serde_json::to_string(&ledger).unwrap()).unwrap();
        assert!(restored.all_blocked(&restored.unresolved(dir.as_path(), dir.as_path()).unwrap()));
    }
}
