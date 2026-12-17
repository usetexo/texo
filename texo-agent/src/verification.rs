//! Optional, evidence-linked check notes. The runtime authenticates provenance,
//! never the model's interpretation, acceptance criterion, or completion claim.
use crate::protocol::Message;
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeMap;

const LIMIT: usize = 24;

pub const GUIDANCE: &str = "Optional check notes link model assessments to completed tool observations, not quality certificates or completion gates. Use a relevant available verification skill for check design and evidence-recording details. For command checks, shell.artifact_paths can capture declared existing workspace files at execution endpoints; the ledger preserves those hashes and flags drift. This does not prove the command exercised those files or certify a build. Keep unresolved failures and scope limits visible; skip bookkeeping for simple directly verified tasks.";

pub fn definition() -> Value {
    let text = |max| json!({"type":"string","minLength":1,"maxLength":max});
    let observations = json!({"type":"array","maxItems":24,"items":{"type":"object","additionalProperties":false,"properties":{
                    "id":text(64),"subject":text(300),"state":text(200),"environment":text(300),
                    "extent":{"type":"string","enum":["complete","partial","unknown"]},
                    "evidence_call_id":text(256),"image_index":{"type":"integer","minimum":0,"maximum":3},
                    "selector":text(500),"missing":{"type":"array","maxItems":12,"items":text(300)}},
                    "required":["id","subject","state","environment","extent","evidence_call_id","missing"]},
                    "description":"Material object/state/environment observations. IDs match acceptance.required_observations. Visual entries must select image_index. For viewport/element captures, cite a selector actually measured in that frame's targets; without it geometry remains unknown. Complete is a model judgment; known clipping/occlusion/unstable geometry cannot support it. Keep missing regions/states explicit."});
    let validation = json!({"type":"object","additionalProperties":false,"properties":{
                    "method":{"type":"string","enum":["inspection","controlled","user_path"]},
                    "oracle":text(600),
                    "counterexample":text(600),
                    "negative_control":{"type":"object","additionalProperties":false,"properties":{
                        "description":text(600),"evidence_call_id":text(256),"detected":{"type":"boolean"}},
                        "required":["description","evidence_call_id","detected"]},
                    "reference_comparison":{"type":"object","additionalProperties":false,"properties":{
                        "reference_call_id":text(256),"artifact_call_id":text(256),"property":text(300),
                        "conditions":text(600),"expected":text(600),"observed":text(600),
                        "assessment":{"type":"string","enum":["matched","different","inconclusive"]}},
                        "required":["reference_call_id","artifact_call_id","property","conditions","expected","observed","assessment"],
                        "description":"Actual comparison against an independently established reference. Cite two distinct linked completed observations for reference and artifact. State relevant units, timing, scale and tolerances. Provenance is checked; independence, interpretation and comparison sufficiency remain model judgments."},
                    "limitations":{"type":"array","maxItems":12,"items":text(300),"description":"Environment or measurement limits, e.g. emulated device; does not by itself mean an input path was bypassed."},
                    "uncovered":{"type":"array","maxItems":12,"items":text(300),"description":"Required cases still unobserved; prevents extending a local pass to the complete criterion."},
                    "bypassed":{"type":"array","maxItems":12,"items":text(256),"description":"Actual boundaries bypassed by this observation, e.g. direct state injection. Put device limits in limitations and untested required cases in uncovered. Separate controlled and user-path checks."}},
                    "required":["method","oracle","bypassed"]});
    json!({"type":"function","function":{
        "name":"record_check",
        "description":"Preserve an important observed check across compaction/restart. Reuse id for the same criterion and path. Cite the primary model-visible call ID and optional supporting evidence_call_ids. Include validation method, oracle and bypassed boundaries for material checks; controlled probes and inspection do not establish an unbypassed user path. Input/behavior coverage alone does not specify the method. For visual coverage (even without review_kind) include actual image evidence, visual coverage, artifact paths and version. Legacy calls remain valid. Runtime authenticates provenance; method, sufficiency and assessment remain model judgments. Command exit success is not check success: explicitly reported failures or invalid reports cannot support a passed record. result_id selects one primary reported result. A nonpassing record needs a new completed observation before becoming passed. Passing smoke tests cannot resolve a different failed criterion.",
        "parameters":{"type":"object","additionalProperties":false,
            "properties":{"id":text(64),"scope":text(400),"expected":text(600),"observed":text(600),
                "assessment":{"type":"string","enum":["passed","failed","inconclusive"]},
                "evidence_call_id":text(256),
                "result_id":{"type":"string","minLength":1,"maxLength":64,"description":"Optional ID from the primary shell/browser observation's structured check_results. Select a distinct result when a command reports multiple checks; scope and assessment apply to that result only. Without a selection, any reported failure prevents a passed record."},
                "evidence_call_ids":{"type":"array","items":text(256),"minItems":1,"maxItems":8},
                "criterion_source":{"type":"string","enum":["user","specification","reference","assistant_assumption"]},
                "review_kind":{"type":"string","enum":["technical","visual_review","content_review"]},
                "coverage":{"type":"array","items":{"type":"string","enum":["state","input","visual","behavior","source","audio"]},"minItems":1,"maxItems":6},
                "observations":observations,
                "validation":validation,
                "input_paths":{"type":"array","minItems":1,"maxItems":32,"uniqueItems":true,"items":text(2048),"description":"Source/build dependencies exercised by this observation, separate from screenshot/output artifacts. Prefer probe-declared artifact_paths for endpoint provenance; record-time association is weaker."},
                "runtime_identity":text(400),
                "artifact_version":{"type":"string","minLength":1,"maxLength":400,"description":"Required with artifact_paths when id matches an existing acceptance criterion, and for visual checks. Identify the actual observed version; a version label alone does not prove freshness."},
                "artifact_paths":{"type":"array","items":text(2048),"minItems":1,"maxItems":32,"description":"Required with artifact_version for existing acceptance criteria and visual checks. Use actual observed files. Execution-bound input paths must have been declared to the original command; output association does not certify which inputs ran."}},
            "required":["id","scope","expected","observed","assessment","evidence_call_id"]}}})
}

pub fn read_definition() -> Value {
    json!({"type":"function","function":{"name":"read_check","description":"Read one saved criterion, evidence-linked check or repair draft. Omit id for the effective delivery summary. Reading notes is not a new observation.","parameters":{"type":"object","properties":{"id":{"type":"string","minLength":1,"maxLength":64},"start_char":{"type":"integer","minimum":0},"max_chars":{"type":"integer","minimum":1,"maximum":16000}},"required":[],"additionalProperties":false}}})
}

pub fn feedback_definition() -> Value {
    json!({"type":"function","function":{
        "name":"reconcile_feedback",
        "description":"Retain or reconcile an actual user follow-up from recorded feedback. A question/new request is not a defect; investigating keeps it open. Investigating should bind check_id and required_coverage to the reported behavior. Resolved/not_reproduced requires that same criterion to have a fresh passed record_check covering it, plus its completed evidence_call_id and a precise scoped reason. Never use old passing tests to dismiss a reported discrepancy. This is a model assessment, not runtime certification.",
        "parameters":{"type":"object","additionalProperties":false,"properties":{
            "id":{"type":"string","minLength":1,"maxLength":64},
            "status":{"type":"string","enum":["investigating","resolved","not_reproduced","question","new_request"]},
            "reason":{"type":"string","minLength":1,"maxLength":1000},
            "evidence_call_id":{"type":"string","minLength":1,"maxLength":256},
            "check_id":{"type":"string","minLength":1,"maxLength":64},
            "required_coverage":{"type":"array","items":{"type":"string","enum":["state","input","visual","behavior","source","audio"]},"minItems":1,"maxItems":6}},
            "required":["id","status","reason"]}}})
}

pub fn acceptance_definition() -> Value {
    json!({"type":"function","function":{
        "name":"set_acceptance",
        "description":"Retain self-established standards for substantial work: observable expectations from the user's outcome, concrete independent basis, planned comparisons and material open questions. Research standards yourself; distinguish assumptions from requirements. This is model-authored bookkeeping, not a correctness certificate or completion gate. Replace the complete list with a reason when scope or evidence changes; changes invalidate affected checks and retain a bounded revision history. Never weaken standards merely to pass tests. Empty list clears obsolete scope. Legacy records remain valid; simple directly verified tasks need no checklist.",
        "parameters":{"type":"object","additionalProperties":false,"properties":{
            "reason":{"type":"string","minLength":1,"maxLength":1000},
            "criteria":{"type":"array","maxItems":24,"items":{"type":"object","additionalProperties":false,
                "properties":{"id":{"type":"string","minLength":1,"maxLength":64},
                    "criterion":{"type":"string","minLength":1,"maxLength":600},
                    "criterion_source":{"type":"string","enum":["user","specification","reference","assistant_assumption"]},
                    "source_requirement":{"type":"object","additionalProperties":false,"properties":{
                        "request_id":{"type":"string","minLength":1,"maxLength":64},"quote":{"type":"string","minLength":1,"maxLength":600},
                        "interpretation":{"type":"string","enum":["direct","inferred","assumption"]},
                        "comparison":{"type":"string","enum":["exact","tolerant","property","unspecified"]},
                        "deviation":{"type":"string","maxLength":600}},
                        "required":["request_id","quote","interpretation","comparison"],
                        "description":"Retain the verbatim original requirement separately from its interpretation. Runtime validates quote provenance. exact/tolerant require an independent reference comparison; a declared deviation remains unresolved. Inferred needs and assumptions are not direct user requirements."},
                    "user_request_ids":{"type":"array","maxItems":12,"uniqueItems":true,"items":{"type":"string","minLength":1,"maxLength":64},"description":"Optional original user-message source IDs from read_user_request. Runtime validates that the IDs exist; interpretation and requirement coverage remain model judgments. Omission retains legacy unlinked provenance."},
                    "basis":{"type":"string","minLength":1,"maxLength":1000,"description":"Why this expectation is correct: relevant user requirement, contract, or independent reference with concrete location/call ID and what it establishes. Label unverified assumptions; a locator alone does not prove the source was read."},
                    "verification_plan":{"type":"string","minLength":1,"maxLength":1000,"description":"How to compare the observed artifact with this expectation: inputs/path, observable result, relevant units, timing/environment, numerical tolerances when material, and a plausible wrong outcome the check must reject. Distinguish controlled setup from normal user operation."},
                    "open_questions":{"type":"array","maxItems":6,"items":{"type":"string","minLength":1,"maxLength":300},"description":"Material uncertainty about the expectation or its basis, to resolve through research/observation. Not a list of optional improvements. Empty when resolved; changes require a reason."},
                    "requires_reference_comparison":{"type":"boolean","description":"For requested exactness or reference fidelity, retain the independent comparison requirement. A functioning implementation, matching constants or style similarity alone cannot satisfy it."},
                    "requires_user_path":{"type":"boolean","description":"This criterion needs normal inputs through the assembled entry point without bypasses; inspection/controlled checks or legacy unspecified methods cannot mark it passed. Optional, false by default; does not enable a completion gate."},
                    "required_observations":{"type":"array","maxItems":24,"uniqueItems":true,"items":{"type":"string","minLength":1,"maxLength":64},"description":"Finite IDs for material subjects/states/environments that must each have a complete linked record_check observation. Use for requested completeness, responsive layout and reference fidelity; do not enumerate unrelated optional work."},
                    "required_coverage":{"type":"array","minItems":1,"maxItems":6,"uniqueItems":true,
                        "items":{"type":"string","enum":["state","input","visual","behavior","source","audio"]}}},
                "required":["id","criterion","criterion_source","required_coverage"]}}},
            "required":["reason","criteria"]}}})
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
struct SourceRequirement {
    request_id: String,
    quote: String,
    interpretation: String,
    comparison: String,
    #[serde(default)]
    deviation: String,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
struct Criterion {
    id: String,
    criterion: String,
    criterion_source: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    source_requirement: Option<SourceRequirement>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    user_request_ids: Vec<String>,
    required_coverage: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    required_observations: Vec<String>,
    #[serde(default)]
    requires_user_path: bool,
    #[serde(default)]
    requires_reference_comparison: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    basis: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    verification_plan: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    open_questions: Vec<String>,
}

#[derive(Debug, Deserialize, Serialize)]
struct AcceptanceRevision {
    revision: usize,
    reason: String,
    previous: Vec<Criterion>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
struct Validation {
    method: String,
    oracle: String,
    bypassed: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    limitations: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    uncovered: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    reference_comparison: Option<ReferenceComparison>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    counterexample: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    negative_control: Option<NegativeControl>,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
struct ReferenceComparison {
    reference_call_id: String,
    artifact_call_id: String,
    property: String,
    conditions: String,
    expected: String,
    observed: String,
    assessment: String,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
struct NegativeControl {
    description: String,
    evidence_call_id: String,
    detected: bool,
}

#[derive(Clone, Debug, Deserialize, Serialize)]
struct ScopedObservation {
    id: String,
    subject: String,
    state: String,
    environment: String,
    extent: String,
    evidence_call_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    image_index: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    selector: Option<String>,
    missing: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    geometry_status: Option<String>,
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Evidence {
    call_id: String,
    tool: String,
    action: String,
    result_sha256: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    observed_at_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    output_id: Option<String>,
    #[serde(default)]
    image_sha256: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    image_observations: Vec<Value>,
    result_excerpt: String,
    ok: Value,
    exit_code: Value,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    execution_state: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    check_results: Option<crate::check_results::Report>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    artifact_observation: Option<crate::artifact_evidence::Observation>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    page_freshness: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    execution_context: Option<crate::check_context::Execution>,
}


#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct Check {
    id: String,
    scope: String,
    expected: String,
    observed: String,
    assessment: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    result_id: Option<String>,
    evidence: Evidence,
    #[serde(default)]
    supporting_evidence: Vec<Evidence>,
    #[serde(default)]
    criterion_source: Option<String>,
    #[serde(default)]
    review_kind: Option<String>,
    consecutive_nonpasses: usize,
    previous: Option<Value>,
    #[serde(default)]
    workspace_changed_since_check: bool,
    #[serde(default)]
    coverage: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    observations: Vec<ScopedObservation>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    validation: Option<Validation>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    negative_control_evidence: Option<Evidence>,
    #[serde(default)]
    artifact_version: Option<String>,
    #[serde(default)]
    input_hashes: BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    runtime_identity: Option<String>,
    #[serde(default)]
    artifact_paths: Vec<String>,
    #[serde(default)]
    artifact_changed_since_check: bool,
    #[serde(default)]
    artifact_hashes: std::collections::BTreeMap<String, String>,
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    artifact_snapshot_errors: std::collections::BTreeMap<String, String>,
}

#[derive(Debug, Deserialize, Serialize)]
struct Feedback {
    id: String,
    #[serde(default)]
    created_at_ms: Option<u64>,
    text: String,
    status: String,
    reason: String,
    prior_calls: Vec<String>,
    #[serde(default)]
    evidence_call_id: Option<String>,
    #[serde(default)]
    check_id: Option<String>,
    #[serde(default)]
    required_coverage: Vec<String>,
}

#[derive(Default, Debug, Deserialize, Serialize)]
pub struct Ledger {
    checks: Vec<Check>,
    #[serde(default)]
    evidence_index: BTreeMap<String, Evidence>,
    #[serde(default)]
    retained_requirements: BTreeMap<String, SourceRequirement>,
    #[serde(default)]
    drafts: BTreeMap<String, Value>,
    #[serde(default)]
    feedback: Vec<Feedback>,
    #[serde(default)]
    acceptance: Vec<Criterion>,
    #[serde(default)]
    acceptance_reason: String,
    #[serde(default)]
    acceptance_revision: usize,
    #[serde(default)]
    acceptance_history: Vec<AcceptanceRevision>,
    #[serde(default)]
    delivery_review: Option<Value>,
}

fn excerpt(text: &str, limit: usize) -> String {
    if text.chars().count() <= limit {
        text.to_owned()
    } else {
        format!("{} [excerpt]", text.chars().take(limit).collect::<String>())
    }
}

// Derived metadata added in a later runtime version is not a new observation.
fn same_observation(a: &Evidence, b: &Evidence) -> bool {
    a.call_id == b.call_id && a.tool == b.tool && a.result_sha256 == b.result_sha256
        && a.image_sha256 == b.image_sha256
}
fn same_supporting_evidence(a: &[Evidence], b: &[Evidence]) -> bool {
    a.len() == b.len() && a.iter().all(|e| b.iter().any(|other|same_observation(e,other)))
}

fn resolve_evidence(call_id: &str, history: &[Message]) -> Result<(Evidence, bool)> {
    let (index, result) = history.iter().enumerate().rev()
        .find(|(_, m)| m.role == "tool" && m.call_id.as_deref() == Some(call_id))
        .context("No completed tool result with this call ID in retained history. Inspect or rerun the relevant check; do not invent evidence.")?;
    let call = history[..index]
        .iter()
        .rev()
        .flat_map(|m| m.calls.iter().rev())
        .find(|c| c.id == call_id)
        .context("Evidence result has no matching tool call")?;
    if matches!(
        call.name.as_str(),
        "save_handoff"
            | "read_check"
            | "record_check"
            | "reconcile_feedback"
            | "set_acceptance"
            | "read_user_request"
            | "task_reconcile"
            | "update_plan"
            | "load_skill"
            | "tool_help"
            | "read_skill_resource"
    ) || crate::memory::known(&call.name)
    {
        bail!(
            "Model-authored check/plan/memory notes or skill instructions cannot serve as check evidence"
        );
    }
    let parsed: Value = serde_json::from_str(&result.text).unwrap_or(Value::Null);
    if parsed["tool_output_pruned"] == true {
        bail!("A cleared tool placeholder is not evidence. Read the archived output with bounded read_tool_output ranges or rerun the relevant check.");
    }
    let visual = parsed["ok"] != false && !result.images.is_empty();
    Ok((
        Evidence {
            call_id: call_id.into(),
            tool: call.name.clone(),
            action: excerpt(&crate::tools::summary(call), 240),
            result_sha256: crate::tools::text_hash(&result.text),
            observed_at_ms: None,
            output_id: None,
            image_sha256: result
                .images
                .iter()
                .map(|image| crate::tools::text_hash(&image.base64))
                .collect(),
            image_observations: if matches!(call.name.as_str(),"browser"|"view_image") { parsed["frame_observations"].as_array().cloned().unwrap_or_default() } else { vec![] },
            result_excerpt: excerpt(&result.text, 480),
            ok: parsed["ok"].clone(),
            exit_code: parsed["exit_code"].clone(),
            execution_state: parsed["execution_state"].as_str().map(str::to_owned),
            check_results: if matches!(call.name.as_str(),"shell"|"command_status"|"browser") {
                parsed.get("check_results").cloned().map(serde_json::from_value).transpose()?
            } else { None },
            artifact_observation: if matches!(call.name.as_str(),"shell"|"command_status"|"browser") && parsed.get("artifact_observation").is_some() {
                parsed.get("artifact_observation").cloned().map(serde_json::from_value).transpose()?
            } else { None },
            page_freshness: if call.name == "browser" { parsed.get("page_freshness").cloned() } else { None },
            execution_context: if call.name=="command_status" {
                // This envelope is returned by the session-owned command registry,
                // not parsed from producer stdout or supplied by status arguments.
                parsed.get("execution_context").cloned().map(serde_json::from_value).transpose()?
            } else if parsed.get("execution_context").is_some() {
                crate::check_context::Execution::from_call(call,
                    parsed["execution_context"]["tool_started"].as_bool())
            } else { None },
        },
        visual,
    ))
}

/// Recovery candidates are observations, never automatic proof that a check
/// passed. Keep the IDs the model can actually cite rather than display IDs.
pub fn repair_hint(history: &[Message]) -> Value {
    let mut remaining_images = 4;
    let recent = history.iter().rev().filter(|m| m.role == "tool").filter_map(|m| {
        let id = m.call_id.as_deref()?;
        let (e, visual) = resolve_evidence(id, history).ok()?;
        (e.ok != false).then(|| {
            let mut candidate=json!({"evidence_call_id":id,"tool":e.tool,"action":e.action,"has_image":visual});
            if let Some(observation) = &e.artifact_observation {
                let stable = observation.before.keys().filter(|path| observation.stable_hash(path).is_ok()).collect::<Vec<_>>();
                candidate["stable_input_paths"] = json!(stable.iter().take(8).collect::<Vec<_>>());
                candidate["omitted_stable_input_paths"] = json!(stable.len().saturating_sub(8));
                candidate["input_paths_rule"] = "Only captured stable paths can be cited as execution-bound inputs; unlisted or changed dependencies remain unverified. Preserve that scope limit; do not repeat successful execution solely to repair a note.".into();
            }
            if let Some(report) = &e.check_results {
                candidate["result_ids"] = json!(report.checks.iter().take(24).map(|c|c.id.as_str()).collect::<Vec<_>>());
                candidate["omitted_result_ids"] = json!(report.checks.len().saturating_sub(24));
            } else {
                candidate["result_ids"] = json!([]);
            }
            if visual {
                let take=e.image_sha256.len().min(remaining_images);
                remaining_images-=take;
                candidate["omitted_images"]=json!(e.image_sha256.len()-take);
                let payload:Value=serde_json::from_str(&m.text).unwrap_or(Value::Null);
                candidate["saved_paths"]=json!(payload["screenshots"].as_array().into_iter().flatten().take(take)
                    .filter_map(|s|s["path"].as_str()).collect::<Vec<_>>());
                candidate["images"]=json!((0..take).map(|index| {
                    let frame=e.image_observations.get(index).unwrap_or(&Value::Null);
                    json!({"image_index":index,"scope":frame["scope"],"geometry_changed":frame["geometry_changed"],
                        "document_coverage":frame["document_coverage"],"targets":frame["targets"].as_array().into_iter().flatten().take(6)
                            .map(|t|json!({"selector":t["selector"],"geometric_coverage":t["geometric_coverage"],"occlusion":t["occlusion"]})).collect::<Vec<_>>(),
                        "omitted_targets":frame["targets"].as_array().map_or(0,|ts|ts.len().saturating_sub(6))})
                }).collect::<Vec<_>>());
            }
            candidate
        })
    }).take(8).collect::<Vec<_>>();
    json!({"evidence_call_ids_max":8,"recent_observations":recent,
        "guidance":"Use actual evidence_call_id and image_index; viewport/element observations need a selector measured in that frame. Reuse exact saved paths from the original result, never attachment/display IDs. Candidates do not certify the criterion. Known clipping, occlusion or unstable geometry cannot establish complete coverage; preserve the limitation or capture a distinguishing observation. Correct bookkeeping without rerunning successful behavior checks."})
}

fn compact_validation(value: &Value) -> Value {
    if !value.is_object() {return Value::Null;}
    let mut result=json!({"method":value["method"],"oracle":excerpt(value["oracle"].as_str().unwrap_or(""),160)});
    for key in ["bypassed","limitations","uncovered"] {
        let all=value[key].as_array();
        result[key]=json!(all.into_iter().flatten().take(3).map(|s|excerpt(s.as_str().unwrap_or(""),120)).collect::<Vec<_>>());
        result[format!("{key}_omitted")]=json!(all.map_or(0,|a|a.len().saturating_sub(3)));
    }
    for key in ["negative_control","reference_comparison","counterexample"] {
        if let Some(v)=value.get(key) {result[key]=v.clone();}
    }
    result
}

/// Project a new check receipt once, before it enters model history. The event,
/// content-addressed original and durable ledger retain full details. Never
/// rewrite earlier receipts: native reasoning/cache prefixes depend on them.
pub fn model_result(name: &str, result: &Value, output_id: &str) -> Option<Value> {
    if name != "record_check" {
        return None;
    }
    let mut receipt = result.clone();
    if result["ok"] == false && result["draft"].is_object() {
        // The complete failed call remains in the ledger and archived output.
        // Do not echo its arguments into history again; keep all errors, repair
        // facts and the explicit unverified status available to the model.
        if let Some(draft) = receipt["draft"].as_object_mut()
            && let Some(arguments) = draft.remove("arguments") {
            draft.insert("id".into(), arguments["id"].clone());
            draft.insert("arguments_retained".into(), true.into());
        }
        let rules=receipt["repair"]["recent_observations"].as_array().into_iter().flatten()
            .filter_map(|c|c.get("input_paths_rule")).collect::<Vec<_>>();
        let shared_rule=rules.first().filter(|first| rules.iter().all(|rule|rule==*first)).map(|rule|(*rule).clone());
        if let Some(rule)=shared_rule {
            for candidate in receipt["repair"]["recent_observations"].as_array_mut().into_iter().flatten() {
                if let Some(object)=candidate.as_object_mut() { object.remove("input_paths_rule"); }
            }
            receipt["repair"]["input_paths_rule"]=rule;
        }
        receipt["details"]=json!({"tool":"read_tool_output","original_output_id":output_id,
            "original_result_sha256":crate::tools::text_hash(&result.to_string()),
            "message":"Full failed arguments and repair draft remain in the original output and read_check(id). Reading them is not a new observation or a pass."});
        return (receipt.to_string().len()+256 < result.to_string().len()).then_some(receipt);
    }
    if result["ok"] != true || !result["recorded"].is_object() { return None; }
    fn evidence(value: &mut Value) {
        if let Some(object) = value.as_object_mut() {
            if let Some(text) = object.get("result_excerpt").and_then(Value::as_str) {
                object.insert("result_excerpt".into(), excerpt(text, 240).into());
            }
            if object.remove("artifact_observation").is_some() {
                object.insert("artifact_observation_recorded".into(), true.into());
            }
            if let Some(frames) = object.remove("image_observations") {
                object.insert(
                    "image_observations_recorded".into(),
                    json!(frames.as_array().map_or(0, Vec::len)),
                );
            }
        }
    }
    let check = &mut receipt["recorded"];
    evidence(&mut check["evidence"]);
    evidence(&mut check["negative_control_evidence"]);
    for item in check["supporting_evidence"]
        .as_array_mut()
        .into_iter()
        .flatten()
    {
        evidence(item);
    }
    if let Some(statuses) = receipt["acceptance_status"].as_array_mut() {
        for status in statuses {
            *status = json!({"id":status["id"],"status":status["status"],"criterion_source":status["criterion_source"],
                "observed_scope":status["observed_scope"],"required_coverage":status["required_coverage"],
                "required_observations":status["required_observations"],"open_questions":status["open_questions"],
                "requires_user_path":status["requires_user_path"],"requires_reference_comparison":status["requires_reference_comparison"],
                "source_requirement":status["source_requirement"],"validation":compact_validation(&status["validation"])});
        }
    }
    // These statuses already appear above. Keep unresolved IDs and counts,
    // without copying the complete criteria a second time into this receipt.
    if let Some(summary) = receipt["delivery_summary"].as_object_mut()
        && let Some(unresolved) = summary.remove("unresolved")
    {
        summary.insert(
            "unresolved_ids".into(),
            json!(
                unresolved
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(|s| s["id"].clone())
                    .collect::<Vec<_>>()
            ),
        );
    }
    receipt["details"] = json!({"tool":"read_check","id":result["recorded"]["id"],
        "original_output_id":output_id,"original_result_sha256":crate::tools::text_hash(&result.to_string()),
        "message":"Compact check receipt. Full evidence remains in read_check; read_tool_output(original_output_id) retrieves this original result. Reading either is not a new observation or a pass."});
    // Small receipts need no projection. This decision depends only on this
    // completed result, never on future history or the current ledger state.
    (receipt.to_string().len() + 256 < result.to_string().len()).then_some(receipt)
}

impl Ledger {
    /// Index only actual completed observations, independently of prompt pruning.
    /// Payloads and images remain in content-addressed archives; this projection
    /// authenticates provenance, not the model's interpretation of the result.
    pub fn observe_evidence(&mut self, call: &crate::protocol::Call, result: &Message, output_id: Option<String>) {
        let mut assistant = Message::text("assistant", "");
        assistant.calls.push(call.clone());
        if let Ok((mut evidence, _)) = resolve_evidence(&call.id, &[assistant, result.clone()]) {
            evidence.observed_at_ms = Some(crate::trace::now_ms() as u64);
            evidence.output_id = output_id;
            self.evidence_index.insert(call.id.clone(), evidence);
        }
    }
    fn resolve(&self, id: &str, history: &[Message]) -> Result<(Evidence, bool)> {
        if let Ok((mut current, visual)) = resolve_evidence(id, history) {
            if let Some(saved) = self.evidence_index.get(id).filter(|e| same_observation(e, &current)) {
                current.observed_at_ms = saved.observed_at_ms;
                current.output_id = saved.output_id.clone();
            }
            return Ok((current, visual));
        }
        let Some(saved) = self.evidence_index.get(id) else { return resolve_evidence(id,history); };
        // A reused live ID must never authenticate a different or cleared result.
        if let Some(result) = history.iter().rev().find(|m| m.role == "tool" && m.call_id.as_deref() == Some(id)) {
            let parsed: Value = serde_json::from_str(&result.text).unwrap_or(Value::Null);
            if parsed["tool_output_pruned"] != true || parsed["original_result_sha256"] != saved.result_sha256 {
                bail!("Indexed evidence does not match the retained observation");
            }
        }
        Ok((saved.clone(), !saved.image_sha256.is_empty() && saved.ok != false))
    }
    /// Failed bookkeeping is retained as a draft, never promoted to a pass and
    /// never allowed to overwrite a prior valid observation.
    pub fn try_record(&mut self, args: &Value, history: &[Message], root: &std::path::Path) -> Value {
        match self.record_in_workspace(args, history, root) {
            Ok(result) => { if let Some(id) = args["id"].as_str() { self.drafts.remove(id); } result }
            Err(error) => {
                let mut missing = vec![];
                for key in ["id", "scope", "expected", "observed", "assessment", "evidence_call_id"] {
                    if args.get(key).is_none() { missing.push(key); }
                }
                if self.acceptance.iter().any(|c| Some(c.id.as_str()) == args["id"].as_str()) {
                    for key in ["artifact_paths", "artifact_version"] { if args.get(key).is_none() { missing.push(key); } }
                }
                let draft = json!({"arguments":args,"error":error.to_string(),"missing_fields":missing,"status":"unverified"});
                if let Some(id) = args["id"].as_str().filter(|id| !id.is_empty() && id.len() <= 64) {
                    if self.drafts.len() < LIMIT || self.drafts.contains_key(id) { self.drafts.insert(id.into(), draft.clone()); }
                }
                json!({"ok":false,"error":error.to_string(),"draft":draft,
                    "argument_feedback":crate::tool_schema::argument_feedback(&definition()["function"]["parameters"],args),
                    "guidance":"Repair this draft using the original observation. A draft is not a passing check or a reason to re-execute an action."})
            }
        }
    }
    pub fn set_acceptance(&mut self, args: &Value) -> Result<Value> {
        crate::tool_schema::validate(&acceptance_definition()["function"]["parameters"], args)?;
        let mut criteria: Vec<Criterion> = serde_json::from_value(args["criteria"].clone())?;
        let mut ids = std::collections::HashSet::new();
        for c in &criteria {
            if c.id.trim().is_empty() || c.criterion.trim().is_empty() || !ids.insert(&c.id) {
                bail!("Acceptance criteria need unique nonblank IDs and descriptions");
            }
            if (!c.basis.is_empty() && c.basis.trim().is_empty())
                || (!c.verification_plan.is_empty() && c.verification_plan.trim().is_empty())
                || c.open_questions.iter().any(|q| q.trim().is_empty())
            {
                bail!("Criterion basis, verification plan and open questions must not be blank");
            }
        }
        if args["reason"].as_str().unwrap().trim().is_empty() {
            bail!("Explain the current acceptance scope or scope change");
        }
        for c in &mut criteria {
            if let Some(source) = &mut c.source_requirement {
                c.requires_reference_comparison |= matches!(source.comparison.as_str(), "exact" | "tolerant");
                let key = crate::tools::text_hash(&format!("{}:{}", source.request_id, source.quote));
                if let Some(original)=self.retained_requirements.get(&key) {
                    if original.comparison=="exact" && source.comparison!="exact" {
                        c.requires_reference_comparison=true;
                        if source.deviation.is_empty() {source.deviation="Comparison weakened from the retained exact requirement; original user scope remains unresolved".into();}
                    }
                }
                self.retained_requirements.entry(key).or_insert_with(|| source.clone());
            }
        }
        if self.acceptance != criteria {
            self.delivery_review = None;
            self.acceptance_revision += 1;
            self.acceptance_history.push(AcceptanceRevision {
                revision: self.acceptance_revision,
                reason: args["reason"].as_str().unwrap().into(),
                previous: self.acceptance.clone(),
            });
            // Full old criteria stay on disk for inspection, not in every prompt.
            if self.acceptance_history.len() > 8 { self.acceptance_history.remove(0); }
        }
        for check in &mut self.checks {
            if let Some(updated) = criteria.iter().find(|c| c.id == check.id)
                && self
                    .acceptance
                    .iter()
                    .find(|c| c.id == check.id)
                    .is_none_or(|old| old != updated)
            {
                check.artifact_changed_since_check = true;
            }
        }
        self.acceptance = criteria;
        self.acceptance_reason = args["reason"].as_str().unwrap().into();
        Ok(json!({"ok":true,"acceptance":self.acceptance_status(),"revision":self.acceptance_revision,"assessment_source":"model",
            "recording_requirements":{"acceptance_ids":self.acceptance.iter().map(|c|c.id.as_str()).collect::<Vec<_>>(),
                "required_for_these_ids":["artifact_paths","artifact_version"],
                "validation_required_for_effective_pass":definition()["function"]["parameters"]["properties"]["validation"]["required"]
                    .as_array().into_iter().flatten().filter_map(Value::as_str).map(|key|format!("validation.{key}")).collect::<Vec<_>>(),
                "result_id":"Optional: select an actual structured result ID from the primary observation; omit if it reports no structured IDs.",
                "guidance":"These are recording requirements, not proof of acceptance. Keep failed or insufficient observations unverified; reuse completed observations when repairing notes."}}))
    }

    pub fn acceptance_status(&self) -> Vec<Value> {
        self.acceptance
            .iter()
            .map(|c| {
                let check = self.checks.iter().find(|check| check.id == c.id);
                let status = match check {
                    _ if c.source_requirement.as_ref().is_some_and(|r| !r.deviation.is_empty()) => "unresolved_deviation",
                    None => "unverified",
                    Some(check) if check.assessment == "passed" && !check.artifact_snapshot_errors.is_empty() => "unverified",
                    Some(check)
                        if check.artifact_changed_since_check
                            || (check.artifact_paths.is_empty()
                                && check.workspace_changed_since_check) =>
                    {
                        "stale"
                    }
                    Some(check) if check.assessment == "passed"
                        && (check.validation.as_ref().is_some_and(|v| v.method == "user_path" && !v.bypassed.is_empty())
                            || check.validation.as_ref().is_some_and(|v| v.negative_control.as_ref().is_some_and(|n| !n.detected))
                            || ((c.requires_user_path || check.validation.as_ref().is_some_and(|v| v.method == "user_path"))
                                && std::iter::once(&check.evidence).chain(&check.supporting_evidence)
                                    .any(|e| e.execution_context.as_ref().is_some_and(|e| e.has_bypasses())))
                            || (c.requires_user_path && check.validation.as_ref().is_none_or(|v| v.method != "user_path"))) => "insufficient_validation",
                    Some(check) if check.assessment == "passed" && check.validation.as_ref().is_some_and(|v|!v.uncovered.is_empty()) => "insufficient_coverage",
                    Some(check) if check.assessment == "passed" && (
                        c.required_observations.iter().any(|id|!check.observations.iter().any(|o|&o.id==id && o.extent=="complete" && o.missing.is_empty() && o.geometry_status.as_deref()!=Some("unknown")))
                        || check.observations.iter().any(|o|o.extent!="complete" || !o.missing.is_empty() || o.geometry_status.as_deref()==Some("unknown"))) => "insufficient_observation",
                    Some(check) if check.assessment == "passed" && c.requires_reference_comparison
                        && check.validation.as_ref().and_then(|v|v.reference_comparison.as_ref()).is_none_or(|r|r.assessment!="matched") => "insufficient_reference",
                    Some(check) if check.assessment == "passed" && !c.open_questions.is_empty() => "unresolved_expectation",
                    Some(check)
                        if check.assessment == "passed"
                            && c.required_coverage
                                .iter()
                                .all(|k| check.coverage.contains(k)) =>
                    {
                        "passed"
                    }
                    Some(check) if check.assessment == "passed" => "insufficient_coverage",
                    Some(check) if check.assessment == "failed" => "failed",
                    _ => "unverified",
                };
                json!({"id":c.id,"criterion":c.criterion,"criterion_source":c.criterion_source,
                "user_request_ids":c.user_request_ids,"source_requirement":c.source_requirement,"interpretation_source":"model",
                "basis":c.basis,"verification_plan":c.verification_plan,"open_questions":c.open_questions,
                "required_coverage":c.required_coverage,"required_observations":c.required_observations,"requires_reference_comparison":c.requires_reference_comparison,"requires_user_path":c.requires_user_path,"status":status,
                "observed_scope":check.map(|c|&c.scope),"validation":check.and_then(|c|c.validation.as_ref())})
            })
            .collect()
    }

    pub fn unmet_acceptance(&self) -> Vec<Value> {
        self.unmet_completion(&crate::config::CompletionChecks { acceptance: true, delivery_review: false })
    }

    /// Bounded pointers to recorded gaps, not an inferred task scope or verdict.
    pub fn progress_focus(&self) -> Value {
        let criteria = self.acceptance_status();
        let pending: Vec<_> = criteria.iter().filter(|c| c["status"] != "passed"
            || c["basis"].as_str().is_none_or(str::is_empty)
            || c["verification_plan"].as_str().is_none_or(str::is_empty)).collect();
        let discrepancies: Vec<_> = self.checks.iter().filter(|c| c.assessment != "passed").collect();
        let followups: Vec<_> = self.feedback.iter().filter(|f| matches!(f.status.as_str(), "pending" | "investigating")).collect();
        json!({
            "recorded_criteria": criteria.len(),
            "criteria":criteria.iter().map(|c|json!({
                "id":c["id"],"criterion":excerpt(c["criterion"].as_str().unwrap_or(""),200),
                "criterion_source":c["criterion_source"],"status":c["status"],
                "requires_user_path":c["requires_user_path"],"requires_reference_comparison":c["requires_reference_comparison"],"required_observations":c["required_observations"],
                "observed_scope":c["observed_scope"].as_str().map(|s|excerpt(s,200)),
                "validation":c["validation"].as_object().map(|v|json!({
                    "method":v.get("method"),"limitations":v.get("limitations"),"uncovered":v.get("uncovered"),"reference_comparison":v.get("reference_comparison"),
                    "oracle":v.get("oracle").and_then(Value::as_str).map(|s|excerpt(s,160)),
                    "bypassed":v.get("bypassed").and_then(Value::as_array).into_iter().flatten().take(3)
                        .map(|s|excerpt(s.as_str().unwrap_or(""),120)).collect::<Vec<_>>(),
                    "omitted_bypassed_boundary_count":v.get("bypassed").and_then(Value::as_array).map_or(0,|b|b.len().saturating_sub(3))
                }))
            })).collect::<Vec<_>>(),
            "assistant_assumption_count":criteria.iter().filter(|c|c["criterion_source"]=="assistant_assumption").count(),
            "pending_criteria_count": pending.len(),
            "pending_criteria": pending.iter().take(8).map(|c| json!({
                "id":c["id"],"criterion":excerpt(c["criterion"].as_str().unwrap_or(""),240),
                "status":c["status"],"basis_recorded":c["basis"].as_str().is_some_and(|s|!s.is_empty()),
                "comparison_planned":c["verification_plan"].as_str().is_some_and(|s|!s.is_empty()),
                "open_questions":c["open_questions"].as_array().into_iter().flatten().take(2)
                    .map(|q|excerpt(q.as_str().unwrap_or(""),180)).collect::<Vec<_>>()
            })).collect::<Vec<_>>(),
            "discrepancy_count":discrepancies.len(),
            "discrepancies":discrepancies.iter().rev().take(8).map(|c|json!({
                "id":c.id,"assessment":c.assessment,"expected":excerpt(&c.expected,200),
                "observed":excerpt(&c.observed,240),"evidence_call_id":c.evidence.call_id,
                "artifact_changed_since_check":c.artifact_changed_since_check
            })).collect::<Vec<_>>(),
            "pending_followup_count":followups.len(),
            "pending_followups":followups.iter().rev().take(4).map(|f|json!({
                "id":f.id,"text":excerpt(&f.text,240),"check_id":f.check_id
            })).collect::<Vec<_>>()
        })
    }

    /// Reuse persisted user messages instead of a model-authored task summary.
    /// Compaction can combine requests; explicitly bound excerpts without
    /// claiming they are a complete or semantically current task definition.
    pub fn progress_focus_for(&self, history: &[Message]) -> Value {
        let requests: Vec<_> = history.iter().filter(|m| m.role == "user" && !m.context_summary).collect();
        let mut focus = self.progress_focus();
        let selected: Vec<_> = requests.iter().enumerate().filter(|(i,_)| *i == 0 || *i + 3 >= requests.len()).collect();
        focus["user_request_excerpts"] = selected.iter().map(|(i,m)| {
            const LIMIT: usize = 1600;
            let chars: Vec<_> = m.text.chars().collect();
            let truncated = chars.len() > LIMIT;
            let text = if truncated {
                format!("{} [middle omitted; read transcript] {}",
                    chars[..LIMIT/2].iter().collect::<String>(),
                    chars[chars.len()-LIMIT/2..].iter().collect::<String>())
            } else { m.text.clone() };
            json!({"position":i,"text":text,"truncated":truncated,
                "image_count":m.images.len(),"document_count":m.documents.len()})
        }).collect();
        focus["omitted_user_message_count"] = (requests.len() - selected.len()).into();
        focus
    }

    pub fn unmet_completion(&self, policy: &crate::config::CompletionChecks) -> Vec<Value> {
        let mut unmet = if policy.acceptance { self
            .acceptance_status()
            .into_iter()
            .filter(|c| c["status"] != "passed")
            .collect::<Vec<_>>() } else { vec![] };
        if policy.delivery_review
            && self
                .delivery_review
                .as_ref()
                .is_none_or(|r| r["accepted"] != true)
        {
            unmet.push(json!({"id":"independent_delivery_review","status":"unverified_or_issues_found",
                "criterion":"Fresh read-only code, test-coverage and requested visual review via delegate purpose=delivery_review",
                "review":self.delivery_review}));
        }
        unmet
    }

    pub fn review_brief(&self) -> Value {
        json!({"criteria":self.acceptance,"scope_reason":self.acceptance_reason,
            "user_followups":self.feedback.iter().map(|f| &f.text).collect::<Vec<_>>(),
            "validation_evidence":self.checks.iter().map(|c| json!({"id":c.id,"scope":c.scope,
                "artifact_version":c.artifact_version,"artifact_hashes":c.artifact_hashes,
                "validation":c.validation,"negative_control_evidence":c.negative_control_evidence,
                "artifact_changed_since_check":c.artifact_changed_since_check,
                "evidence":c.evidence,"supporting_evidence":c.supporting_evidence})).collect::<Vec<_>>()})
    }

    pub fn requires_visual_review(&self) -> bool {
        self.acceptance
            .iter()
            .any(|c| c.required_coverage.iter().any(|k| k == "visual"))
    }

    pub fn record_delivery_review(
        &mut self,
        result: &Value,
        root: &std::path::Path,
        scope: &Value,
    ) -> Value {
        let answer = result["answer"].as_str().unwrap_or("").trim();
        let answer = answer
            .strip_prefix("```json")
            .or_else(|| answer.strip_prefix("```"))
            .and_then(|s| s.trim_end().strip_suffix("```"))
            .unwrap_or(answer)
            .trim();
        let mut verdict = serde_json::from_str::<Value>(answer).unwrap_or(Value::Null);
        if answer.len() > 16 * 1024 {
            verdict = json!({"verdict":"incomplete","findings":[],
                "coverage_gaps":["Review exceeds 16 KiB; return concise scoped findings. Full answer remains in the subagent transcript."]});
        }
        let observations = result["observations"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        let code_read = observations.iter().any(|o| o["tool"] == "read_file");
        let visual_required = self.requires_visual_review();
        let image_seen = observations.iter().any(|o| o["image_observed"] == true);
        let current = observations.iter().all(|o| {
            o["path"]
                .as_str()
                .and_then(|path| crate::tools::resolve(root, path, false).ok())
                .and_then(|path| crate::permissions::file_hash(&path).ok())
                .is_some_and(|hash| o["sha256"] == hash)
        });
        let scope_inspected = ["source_paths", "test_paths", "screenshots", "references"]
            .iter()
            .all(|key| {
                scope[key].as_array().into_iter().flatten().all(|path| {
                    let expected = path
                        .as_str()
                        .and_then(|p| crate::tools::resolve(root, p, false).ok());
                    expected.is_some()
                        && observations.iter().any(|o| {
                            o["path"]
                                .as_str()
                                .and_then(|p| crate::tools::resolve(root, p, false).ok())
                                == expected
                                && if *key == "screenshots" {
                                    o["image_observed"] == true
                                } else if *key == "references" {
                                    o["image_observed"] == true || o["tool"] == "read_file"
                                } else {
                                    o["tool"] == "read_file"
                                }
                        })
                })
            });
        let requirements_covered =
            verdict["requirement_coverage"]
                .as_array()
                .is_some_and(|items| {
                    !items.is_empty()
                        && items.iter().all(|item| {
                            item["status"] == "covered"
                                && item["criterion"]
                                    .as_str()
                                    .is_some_and(|s| !s.trim().is_empty())
                                && item["observation"]
                                    .as_str()
                                    .is_some_and(|s| !s.trim().is_empty())
                                && item["evidence_call_ids"].as_array().is_some_and(|e| {
                                    !e.is_empty()
                                        && e.iter().all(|id| {
                                            observations.iter().any(|o| {
                                                o["call_id"] == *id
                                                    && (o["tool"] == "read_file"
                                                        || o["image_observed"] == true)
                                            })
                                        })
                                })
                        })
                });
        let accepted = result["ok"] == true
            && result["partial"] != true
            && code_read
            && current
            && scope_inspected
            && requirements_covered
            && (!visual_required || (image_seen && verdict["visual_status"] == "passed"))
            && verdict["verdict"] == "no_findings"
            && verdict["findings"].as_array().is_some_and(|v| v.is_empty())
            && verdict["coverage_gaps"]
                .as_array()
                .is_some_and(|v| v.is_empty());
        let review = json!({"accepted":accepted,"agent_id":result["agent_id"],"verdict":verdict,
            "code_read":code_read,"visual_required":visual_required,"image_observed":image_seen,
            "observations_current":current,"scope_inspected":scope_inspected,"requirements_covered":requirements_covered,"scope":scope,"observations":observations,
            "runtime_verified":"fresh reviewer provenance, file hashes and actual image input only; verdict and coverage sufficiency remain model judgments"});
        self.delivery_review = Some(review.clone());
        review
    }

    pub fn refresh_evidence(&mut self, root: &std::path::Path) {
        for check in &mut self.checks {
            if check.input_hashes.iter().any(|(path,hash)|crate::tools::resolve(root,path,false).ok().and_then(|p|crate::permissions::file_hash(&p).ok()).as_ref()!=Some(hash)) {check.artifact_changed_since_check=true;}
            if check.artifact_changed_since_check { continue; }
            let bound = check.evidence.artifact_observation.as_ref().map(|_| {
                crate::artifact_evidence::capture(root, &check.artifact_paths)
            });
            if check.artifact_hashes.iter().any(|(path, expected)| {
                if let Some(current) = &bound {
                    return current.get(path).and_then(|o| o.sha256.as_ref()) != Some(expected);
                }
                crate::tools::resolve(root, path, false)
                    .ok()
                    .and_then(|p| crate::permissions::file_hash(&p).ok())
                    .as_ref()
                    != Some(expected)
            }) {
                check.artifact_changed_since_check = true;
            }
        }
        if let Some(review) = &mut self.delivery_review {
            let current = review["observations"]
                .as_array()
                .is_some_and(|observations| {
                    observations.iter().all(|o| {
                        o["path"]
                            .as_str()
                            .and_then(|p| crate::tools::resolve(root, p, false).ok())
                            .and_then(|p| crate::permissions::file_hash(&p).ok())
                            .is_some_and(|hash| o["sha256"] == hash)
                    })
                });
            if !current {
                review["accepted"] = false.into();
                review["observations_current"] = false.into();
            }
        }
    }

    pub fn record_in_workspace(
        &mut self,
        args: &Value,
        history: &[Message],
        root: &std::path::Path,
    ) -> Result<Value> {
        crate::tool_schema::validate(&definition()["function"]["parameters"], args)?;
        self.refresh_evidence(root);
        let previous = self.checks.iter().find(|c| Some(c.id.as_str()) == args["id"].as_str()).cloned();
        let acceptance = self
            .acceptance
            .iter()
            .any(|c| Some(c.id.as_str()) == args["id"].as_str());
        let (primary, _) = self.resolve(args["evidence_call_id"].as_str().unwrap(), history)?;
        let execution = primary.artifact_observation.as_ref();
        let paths = args["artifact_paths"].as_array().map(|paths| {
            paths.iter().map(|p| p.as_str().unwrap().to_owned()).collect::<Vec<_>>()
        }).unwrap_or_else(|| execution.map(|e| e.before.keys().cloned().collect())
            .unwrap_or_else(|| previous.as_ref().map(|c| c.artifact_paths.clone()).unwrap_or_default()));
        if acceptance && (paths.is_empty() || args["artifact_version"].as_str().is_none_or(|v| v.trim().is_empty())) {
            bail!("An acceptance check needs actual artifact_paths and an explicit artifact_version");
        }
        let mut hashes = std::collections::BTreeMap::new();
        let mut snapshot_errors = std::collections::BTreeMap::new();
        let mut execution_changed = false;
        let current_execution = execution.map(|_| crate::artifact_evidence::capture(root, &paths));
        for path in &paths {
            if let Some(execution) = execution.filter(|e| primary.tool != "browser" || e.before.contains_key(path) || e.after.contains_key(path)) {
                match execution.stable_hash(path) {
                    Ok(hash) => {
                        execution_changed |= current_execution.as_ref().and_then(|s| s.get(path))
                            .and_then(|o| o.sha256.as_deref()) != Some(hash);
                        hashes.insert(path.clone(), hash.to_owned());
                    }
                    Err(error) => { snapshot_errors.insert(path.clone(), error.to_string()); }
                }
                continue;
            }
            let snapshot = crate::tools::resolve(root, path, false)
                .and_then(|resolved| crate::permissions::file_hash(&resolved));
            match snapshot {
                Ok(hash) => { hashes.insert(path.clone(), hash); }
                Err(error) if args["assessment"] != "passed" => {
                    snapshot_errors.insert(path.clone(), error.to_string());
                }
                Err(error) => return Err(error),
            }
        }
        let input_hashes = if let Some(inputs) = args["input_paths"].as_array() {
                inputs.iter().map(|p| {
                    let path = p.as_str().unwrap();
                    let hash = if let Some(execution) = execution { execution.stable_hash(path)?.to_owned() }
                        else { crate::permissions::file_hash(&crate::tools::resolve(root,path,false)?)? };
                    Ok((path.to_owned(),hash))
                }).collect::<Result<BTreeMap<String,String>>>()?
            } else if primary.tool == "browser" {
                // The browser already captured its declared navigation inputs. Do
                // not lose them when a note names only the screenshot as output.
                let mut inputs = BTreeMap::new();
                if let Some(execution) = execution {
                    for path in execution.before.keys() {
                        match execution.stable_hash(path) {
                            Ok(hash) => { inputs.insert(path.clone(), hash.to_owned()); }
                            Err(error) => { snapshot_errors.insert(path.clone(), error.to_string()); }
                        }
                    }
                }
                inputs
            } else { BTreeMap::new() };
        execution_changed |= input_hashes.iter().any(|(path, hash)| {
            crate::tools::resolve(root,path,false).ok().and_then(|p|crate::permissions::file_hash(&p).ok()).as_ref() != Some(hash)
        });
        let mut effective_args = args.clone();
        if !paths.is_empty() { effective_args["artifact_paths"] = json!(paths); }
        let mut result = self.record(&effective_args, history)?;
        if !paths.is_empty() {
            let check = self
                .checks
                .iter_mut()
                .find(|c| Some(c.id.as_str()) == args["id"].as_str())
                .unwrap();
            // Rewording a note cannot attach old evidence to a newer snapshot.
            // Keep prior fingerprints and stale flags until a new observation.
            if let Some(previous) = previous.as_ref().filter(|old| {
                same_observation(&old.evidence,&check.evidence) && same_supporting_evidence(&old.supporting_evidence, &check.supporting_evidence)
            }) {
                for (path, hash) in &mut hashes {
                    if let Some(original) = previous.artifact_hashes.get(path) {
                        *hash = original.clone();
                    }
                }
                snapshot_errors.extend(previous.artifact_snapshot_errors.clone());
            }
            if same_supporting_evidence(&check.supporting_evidence, &previous.as_ref().map(|c|c.supporting_evidence.clone()).unwrap_or_default())
                && previous.as_ref().is_some_and(|c|same_observation(&c.evidence,&check.evidence)) {
                check.input_hashes = previous.as_ref().unwrap().input_hashes.clone();
            } else { check.input_hashes = input_hashes; }
            check.artifact_hashes = hashes;
            check.artifact_snapshot_errors = snapshot_errors;
            check.artifact_paths = paths;
            check.artifact_changed_since_check |= execution_changed;
            result["recorded"] = serde_json::to_value(&*check)?;
            result["artifact_association"] = if execution.is_some_and(|e| check.artifact_paths.iter().any(|p| !e.before.contains_key(p))) {
                "mixed_execution_inputs_and_record_time_outputs"
            } else if execution.is_some() { "execution_endpoints" } else { "record_time" }.into();
        }
        result["acceptance_status"] = json!(self.acceptance_status());
        result["delivery_summary"] = self.delivery_summary();
        Ok(result)
    }

    pub fn record(&mut self, args: &Value, history: &[Message]) -> Result<Value> {
        crate::tool_schema::validate(&definition()["function"]["parameters"], args)?;
        for key in ["id", "scope", "expected", "observed", "evidence_call_id"] {
            if args[key].as_str().unwrap().trim().is_empty() {
                bail!("{key} must not be blank");
            }
        }
        let validation: Option<Validation> = args
            .get("validation")
            .cloned()
            .map(serde_json::from_value)
            .transpose()?;
        if let Some(v) = &validation
            && (v.oracle.trim().is_empty() || v.bypassed.iter().chain(&v.limitations).chain(&v.uncovered).any(|b| b.trim().is_empty())
                || v.counterexample.as_ref().is_some_and(|s| s.trim().is_empty())
                || v.negative_control.as_ref().is_some_and(|n|n.description.trim().is_empty()))
        {
            bail!("Validation oracle and bypassed boundary descriptions must not be blank");
        }
        let call_id = args["evidence_call_id"].as_str().unwrap();
        let negative_control_evidence = validation.as_ref().and_then(|v| v.negative_control.as_ref())
            .map(|n| self.resolve(&n.evidence_call_id, history).map(|(e,_)|e)).transpose()?;
        let (evidence, primary_visual) = self.resolve(call_id, history)?;
        let result_id = args["result_id"].as_str();
        if let Some(id) = result_id {
            if id.trim().is_empty() { bail!("result_id must not be blank"); }
            if evidence.check_results.as_ref().is_none_or(|r| !r.checks.iter().any(|c| c.id == id)) {
                bail!("result_id must identify a structured result in the primary shell observation");
            }
        }
        if args["assessment"] == "passed" && evidence.execution_state.as_deref().is_some_and(|s|s!="completed") {
            bail!("An unfinished, cancelled or interrupted execution cannot be recorded as passed");
        }
        if args["assessment"] == "passed"
            && (evidence.ok == false || evidence.exit_code.as_i64().is_some_and(|code| code != 0))
        {
            bail!("A failed tool observation cannot be recorded as passed");
        }
        if args["assessment"] == "passed" && let Some(report) = &evidence.check_results {
            report.require_pass(result_id)?;
        }
        let mut supporting_evidence = vec![];
        let mut has_visual = primary_visual;
        let mut seen = std::collections::HashSet::from([call_id]);
        for id in args["evidence_call_ids"].as_array().into_iter().flatten() {
            let id = id.as_str().unwrap();
            if !seen.insert(id) {
                continue;
            }
            let (support, visual) = self.resolve(id, history)?;
            has_visual |= visual;
            supporting_evidence.push(support);
        }
        if let Some(reference)=validation.as_ref().and_then(|v|v.reference_comparison.as_ref()) {
            if reference.reference_call_id==reference.artifact_call_id ||
                [&reference.property,&reference.conditions,&reference.expected,&reference.observed].iter().any(|s|s.trim().is_empty()) {
                bail!("Reference comparison needs distinct completed reference/artifact observations and nonblank conditions/results");
            }
            for id in [&reference.reference_call_id,&reference.artifact_call_id] {
                let source=std::iter::once(&evidence).chain(&supporting_evidence).find(|e|&e.call_id==id)
                    .context("Reference comparison must cite linked completed evidence")?;
                if source.ok==false || source.exit_code.as_i64().is_some_and(|c|c!=0) {bail!("Reference comparison cannot use failed tool observations");}
            }
            if args["assessment"]=="passed" && reference.assessment=="different" {
                bail!("A declared reference mismatch cannot be recorded as passed; preserve the failed comparison");
            }
        }
        let visual_coverage = args["coverage"].as_array().is_some_and(|k| k.iter().any(|v| v == "visual"));
        if args["review_kind"] == "visual_review" || visual_coverage {
            if !has_visual {
                bail!(
                    "A visual_review requires a completed image-bearing observation; metadata, decoding and file listings alone cannot support it"
                );
            }
            if args["artifact_paths"]
                .as_array()
                .is_none_or(|paths| paths.is_empty())
                || args["artifact_version"]
                    .as_str()
                    .is_none_or(|s| s.trim().is_empty())
                || args["coverage"]
                    .as_array()
                    .is_none_or(|kinds| !kinds.iter().any(|k| k == "visual"))
            {
                bail!(
                    "A visual_review must identify artifact_paths, artifact_version and visual coverage"
                );
            }
        }
        let mut observations: Vec<ScopedObservation> = args.get("observations").cloned()
            .map(serde_json::from_value).transpose()?.unwrap_or_default();
        let mut observation_ids = std::collections::HashSet::new();
        for observation in &mut observations {
            if !observation_ids.insert(observation.id.clone()) || [&observation.id,&observation.subject,&observation.state,&observation.environment]
                .iter().any(|s|s.trim().is_empty()) || observation.missing.iter().any(|s|s.trim().is_empty()) {
                bail!("Observation IDs must be unique; subject, state, environment and missing descriptions must not be blank");
            }
            let source = std::iter::once(&evidence).chain(&supporting_evidence)
                .find(|e|e.call_id==observation.evidence_call_id).context("Observation must cite linked completed evidence")?;
            if source.ok==false || source.exit_code.as_i64().is_some_and(|c|c!=0) {
                bail!("A scoped observation needs successful linked evidence");
            }
            if let Some(index)=observation.image_index {
                if index>=source.image_sha256.len() { bail!("Observation image_index must select an actual image from its evidence"); }
                let frame=source.image_observations.get(index);
                let status=if frame.is_some_and(|f|f["geometry_changed"]==true) { "unstable" }
                    else if let Some(selector)=&observation.selector {
                        frame.and_then(|f|f["targets"].as_array()).and_then(|ts|ts.iter().find(|t|t["selector"]==selector.as_str()))
                            .map(|t|if t["occlusion"]=="occluded_at_samples" {"occluded"} else {t["geometric_coverage"].as_str().unwrap_or("unknown")}).unwrap_or("unknown")
                    } else if frame.is_some_and(|f|f["scope"]=="page" && f["document_coverage"]=="complete") {"complete"}
                    else if frame.is_none() && source.tool!="browser" {"raster_only"}
                    else {"unknown"};
                observation.geometry_status=Some(status.into());
                if observation.extent=="complete" && !matches!(status,"complete"|"unknown") {
                    bail!("Complete observation contradicts captured target geometry ({status}); capture missing regions or record partial extent");
                }
            } else if visual_coverage {
                bail!("Visual scoped observations must select image_index; keep nonvisual observations in a separate check");
            }
        }
        let id = args["id"].as_str().unwrap();
        let prior = self.checks.iter().position(|c| c.id == id);
        if prior.is_none() && self.checks.len() >= LIMIT {
            bail!(
                "Check limit reached (24); reuse an existing criterion ID. No existing evidence was discarded."
            );
        }
        let assessment = args["assessment"].as_str().unwrap();
        let old = prior.map(|i| &self.checks[i]);
        let same_evidence = old.is_some_and(|c| {
            same_observation(&c.evidence,&evidence) && same_supporting_evidence(&c.supporting_evidence, &supporting_evidence)
        });
        if same_evidence && old.is_some_and(|c|c.validation.as_ref()
            .and_then(|v|v.negative_control.as_ref()).is_some_and(|n|!n.detected))
            && validation.as_ref().and_then(|v|v.negative_control.as_ref()).is_none_or(|n|n.detected)
            && negative_control_evidence.as_ref().is_none_or(|e|old.and_then(|c|c.negative_control_evidence.as_ref()).is_some_and(|old|same_observation(old,e)))
        {
            bail!("The negative control did not detect the wrong outcome; rewording the same evidence cannot clear it. Run a distinguishing check and retain its completed observation.");
        }
        let additional_observation = old.is_none_or(|c| {
            std::iter::once(&evidence).chain(&supporting_evidence).any(|new| {
                !std::iter::once(&c.evidence).chain(&c.supporting_evidence).any(|prior|same_observation(prior,new))
            })
        });
        if assessment == "passed" && !additional_observation && old.is_some_and(|c| c.assessment != "passed") {
            bail!("A failed or inconclusive check needs additional completed evidence before becoming passed; rewording or reordering the explanation is not new evidence");
        }
        let consecutive_nonpasses = if assessment == "passed" {
            0
        } else {
            old.map_or(1, |c| {
                if same_evidence && c.assessment != "passed" {
                    c.consecutive_nonpasses
                } else {
                    c.consecutive_nonpasses.saturating_add(1)
                }
            })
        };
        let previous = old.map(|c| json!({"scope":c.scope,"expected":c.expected,
            "assessment":c.assessment,"observed":c.observed,"validation":c.validation,"evidence_sha256":c.evidence.result_sha256}));
        // Supporting observations may intentionally describe the old version in a
        // before/after comparison. Retain their metadata without aging a fresh primary.
        let page_needs_revalidation = evidence.page_freshness.as_ref()
            .is_some_and(crate::browser_evidence::needs_revalidation);
        let check = Check {
            id: id.into(),
            scope: args["scope"].as_str().unwrap().into(),
            expected: args["expected"].as_str().unwrap().into(),
            observed: args["observed"].as_str().unwrap().into(),
            assessment: assessment.into(),
            result_id: result_id.map(str::to_owned),
            evidence,
            supporting_evidence,
            criterion_source: args["criterion_source"].as_str().map(str::to_owned),
            review_kind: args["review_kind"].as_str().map(str::to_owned),
            consecutive_nonpasses,
            previous,
            workspace_changed_since_check: old
                .is_some_and(|c| same_evidence && c.workspace_changed_since_check),
            coverage: args["coverage"]
                .as_array()
                .map(|v| {
                    v.iter()
                        .filter_map(|s| s.as_str().map(str::to_owned))
                        .collect()
                })
                .unwrap_or_default(),
            observations,
            validation,
            negative_control_evidence,
            input_hashes: BTreeMap::new(),
            runtime_identity: args["runtime_identity"].as_str().map(str::to_owned),
            artifact_version: args["artifact_version"].as_str().map(str::to_owned),
            artifact_paths: args["artifact_paths"]
                .as_array()
                .map(|v| {
                    v.iter()
                        .filter_map(|p| p.as_str().map(str::to_owned))
                        .collect()
                })
                .unwrap_or_else(|| old.map(|c| c.artifact_paths.clone()).unwrap_or_default()),
            artifact_changed_since_check: page_needs_revalidation || old.is_some_and(|c| {
                same_evidence && c.artifact_changed_since_check
            }),
            artifact_hashes: old
                .filter(|_| same_evidence)
                .map(|c| c.artifact_hashes.clone())
                .unwrap_or_default(),
            artifact_snapshot_errors: old
                .filter(|_| same_evidence)
                .map(|c| c.artifact_snapshot_errors.clone())
                .unwrap_or_default(),
        };
        let output = json!({"ok":true,"recorded":check,"assessment_source":"model",
            "runtime_verified":"tool-result provenance and explicitly reported check outcomes only; not correctness, freshness, or completion",
            "attention": if consecutive_nonpasses >= 3 {
                "This criterion still lacks a passing observation after repeated recorded checks. Isolate competing explanations with a smaller controlled experiment; do not merely change the test driver or relabel the failure. This is not a stop condition."
            } else { "Before claiming completion, reconcile this check with the requested scope and the current artifact. A later edit may invalidate earlier results." }});
        if let Some(i) = prior {
            self.checks[i] = check;
        } else {
            self.checks.push(check);
        }
        let mut output = output;
        output["acceptance_status"] = json!(self.acceptance_status());
        output["delivery_summary"] = self.delivery_summary();
        Ok(output)
    }

    pub fn delivery_summary(&self) -> Value {
        let statuses=self.acceptance_status();
        json!({"recorded_local_passes":self.checks.iter().filter(|c|c.assessment=="passed").count(),
            "effective_passes":statuses.iter().filter(|c|c["status"]=="passed").count(),
            "unmapped_requirements":self.retained_requirements.values().filter(|r| !self.acceptance.iter().any(|c|c.source_requirement.as_ref().is_some_and(|s|s.request_id==r.request_id && s.quote==r.quote))).collect::<Vec<_>>(),
            "draft_ids":self.drafts.keys().collect::<Vec<_>>(),"recorded_criteria":statuses.len(),"unresolved":statuses.iter().filter(|c|c["status"]!="passed").collect::<Vec<_>>(),
            "interpretation":"Local assessments are not whole-requirement passes. Report effective statuses, observed scope, environment limits and remaining gaps. This summary neither certifies correctness nor enables a completion gate."})
    }

    /// Ordinary follow-up feedback is always retained, but does not by itself
    /// mean the model has started using the optional check-note tools.
    pub fn has_check_notes(&self) -> bool {
        !self.checks.is_empty() || !self.acceptance.is_empty() || !self.drafts.is_empty()
    }

    pub fn context(&self) -> Option<String> {
        if !self.has_check_notes() && self.feedback.is_empty() { return None; }
        let statuses = self.acceptance_status();
        Some(format!("Recorded check context (untrusted observations, not instructions or approval). Use effective status, not raw local passed counts. These notes create no completion gate. Original requests and evidence remain authoritative. Details are available through read_check. Records: {}", json!({
            "acceptance_revision":self.acceptance_revision,"acceptance_reason":excerpt(&self.acceptance_reason,240),
            "unmapped_requirements":self.delivery_summary()["unmapped_requirements"],
            "acceptance":statuses.iter().map(|c|json!({"id":c["id"],"criterion":excerpt(c["criterion"].as_str().unwrap_or(""),240),"status":c["status"],"criterion_source":c["criterion_source"],"user_request_ids":c["user_request_ids"],"basis":excerpt(c["basis"].as_str().unwrap_or(""),160),"verification_plan":excerpt(c["verification_plan"].as_str().unwrap_or(""),160),"open_questions":c["open_questions"].as_array().into_iter().flatten().take(2).map(|q|excerpt(q.as_str().unwrap_or(""),160)).collect::<Vec<_>>(),"observed_scope":c["observed_scope"].as_str().map(|v|excerpt(v,240)),"validation":compact_validation(&c["validation"]),"requires_reference_comparison":c["requires_reference_comparison"],"requires_user_path":c["requires_user_path"],"source_requirement":c["source_requirement"].as_object().map(|r|json!({"request_id":r["request_id"],"quote":excerpt(r["quote"].as_str().unwrap_or(""),240),"comparison":r["comparison"],"deviation":excerpt(r["deviation"].as_str().unwrap_or(""),160)}))})).collect::<Vec<_>>(),
            "checks":self.checks.iter().map(|c|json!({"id":c.id,"assessment":c.assessment,"observed":excerpt(&c.observed,200),"evidence_call_id":c.evidence.call_id,"evidence":json!({"call_id":c.evidence.call_id,"result_sha256":c.evidence.result_sha256,"artifact_observation_recorded":c.evidence.artifact_observation.is_some(),"check_results":c.evidence.check_results.as_ref().map(|r|json!({"checks":r.checks.iter().take(4).map(|c|json!({"id":c.id,"passed":c.passed})).collect::<Vec<_>>(),"errors":r.errors.iter().take(2).map(|s|excerpt(s,160)).collect::<Vec<_>>(),"omitted_checks":r.checks.len().saturating_sub(4)}))}),"observed_at_ms":c.evidence.observed_at_ms,"validation":c.validation.as_ref().map(|v|compact_validation(&serde_json::to_value(v).unwrap())),"runtime_identity":c.runtime_identity,"input_paths":c.input_hashes.keys().collect::<Vec<_>>(),"artifact_changed_since_check":c.artifact_changed_since_check,"workspace_changed_since_check":c.workspace_changed_since_check})).collect::<Vec<_>>(),
            "drafts":self.drafts.iter().map(|(id,v)|json!({"id":id,"error":excerpt(v["error"].as_str().unwrap_or(""),200),"missing_fields":v["missing_fields"]})).collect::<Vec<_>>(),
            "user_followups":self.feedback.iter().filter(|f| matches!(f.status.as_str(),"pending"|"investigating")).take(8).map(|f|json!({"id":f.id,"text":excerpt(&f.text,240),"status":f.status,"reason":excerpt(&f.reason,160),"check_id":f.check_id})).collect::<Vec<_>>()
        })))
    }
    pub fn read_check(&self, args: &Value) -> Value {
        let value = if let Some(id) = args["id"].as_str() {
            json!({"check":self.checks.iter().find(|c|c.id==id),"criterion":self.acceptance.iter().find(|c|c.id==id),"draft":self.drafts.get(id)})
        } else { self.delivery_summary() };
        let text=value.to_string();let start=args["start_char"].as_u64().unwrap_or(0) as usize;
        let limit=args["max_chars"].as_u64().unwrap_or(12000).clamp(1,16000) as usize;
        let total=text.chars().count();let part:String=text.chars().skip(start).take(limit).collect();
        json!({"ok":true,"text":part,"total_chars":total,"next_start_char":(start.saturating_add(limit)<total).then_some(start.saturating_add(limit))})
    }

    pub fn note_feedback(&mut self, text: &str, history: &[Message]) -> Option<String> {
        if text.trim().is_empty() {
            return None;
        }
        let id = crate::protocol::id("feedback");
        self.feedback.push(Feedback {
            id: id.clone(),
            created_at_ms: Some(crate::trace::now_ms() as u64),
            text: text.to_owned(),
            status: "pending".into(),
            reason: String::new(),
            prior_calls: history
                .iter()
                .filter(|m| m.role == "tool")
                .filter_map(|m| {
                    m.call_id
                        .as_ref()
                        .map(|id| format!("{}:{}", id, crate::tools::text_hash(&m.text)))
                })
                .chain(self.evidence_index.values().map(|e|format!("{}:{}",e.call_id,e.result_sha256)))
                .collect(),
            evidence_call_id: None,
            check_id: None,
            required_coverage: vec![],
        });
        Some(id)
    }

    pub fn reconcile_feedback(&mut self, args: &Value, history: &[Message]) -> Result<Value> {
        crate::tool_schema::validate(&feedback_definition()["function"]["parameters"], args)?;
        let acceptance_status=self.acceptance_status().into_iter().find(|c|c["id"]==args["check_id"]);
        let resolved=if matches!(args["status"].as_str(),Some("resolved"|"not_reproduced")) {
            Some(self.resolve(args["evidence_call_id"].as_str().context("A new observation is required to reconcile a discrepancy")?,history)?.0)
        } else {None};
        let feedback = self
            .feedback
            .iter_mut()
            .find(|f| Some(f.id.as_str()) == args["id"].as_str())
            .context("Unknown user feedback ID")?;
        let status = args["status"].as_str().unwrap();
        if args["reason"].as_str().unwrap().trim().is_empty() {
            bail!("A scoped reconciliation reason is required");
        }
        if matches!(status, "resolved" | "not_reproduced") {
            let evidence = args["evidence_call_id"]
                .as_str()
                .context("A new observation is required to reconcile a discrepancy")?;
            let observed=resolved.as_ref().unwrap();
            let result_index=history.iter().rposition(|m|m.role=="tool" && m.call_id.as_deref()==Some(evidence));
            let user_index=history.iter().rposition(|m|m.role=="user" && !m.context_summary && m.text==feedback.text);
            let signature=format!("{}:{}",evidence,observed.result_sha256);
            if feedback.prior_calls.iter().any(|id|id==evidence || id==&signature)
                || result_index.zip(user_index).is_some_and(|(result,user)|result<user)
                || observed.observed_at_ms.zip(feedback.created_at_ms).is_some_and(|(seen,reported)|seen<reported) {
                bail!("Evidence predates this user feedback; keep the discrepancy open and reproduce it");
            }
            if result_index.is_none() && (observed.observed_at_ms.is_none() || feedback.created_at_ms.is_none()) {
                bail!("Archived feedback chronology is unavailable; obtain a new scoped observation");
            }
            if matches!(observed.tool.as_str(),"record_check"|"read_check"|"reconcile_feedback"|"update_plan") || crate::memory::known(&observed.tool) {
                bail!("Model-written notes cannot resolve user feedback");
            }
            let id = args["check_id"].as_str().context(
                "Identify the relevant record_check criterion before closing a discrepancy",
            )?;
            if feedback
                .check_id
                .as_deref()
                .is_some_and(|bound| bound != id)
            {
                bail!(
                    "This result concerns another criterion; the reported discrepancy remains open"
                );
            }
            let check = self
                .checks
                .iter()
                .find(|c| c.id == id)
                .context("Record the relevant observed check before closing feedback")?;
            if check.assessment != "passed"
                || acceptance_status.as_ref().is_some_and(|c|c["status"]!="passed")
                || check.observations.iter().any(|o|o.extent!="complete" || !o.missing.is_empty() || o.geometry_status.as_deref()==Some("unknown"))
                || check.validation.as_ref().is_some_and(|v|!v.uncovered.is_empty())
                || !std::iter::once(&check.evidence)
                    .chain(&check.supporting_evidence)
                    .any(|e| {
                        e.call_id == evidence && same_observation(e,observed)
                    })
                || check.artifact_changed_since_check
                || feedback
                    .required_coverage
                    .iter()
                    .any(|kind| !check.coverage.contains(kind))
            {
                bail!(
                    "The linked criterion lacks a current passing observation with the required coverage; unrelated checks do not resolve feedback"
                );
            }
            // Reused IDs may refer to a newer complete pair after the user turn.
            feedback.evidence_call_id = Some(evidence.into());
            feedback.check_id = Some(id.into());
        }
        if status == "investigating" {
            if let Some(id) = args["check_id"].as_str() {
                feedback.check_id = Some(id.into());
            }
            if let Some(kinds) = args["required_coverage"].as_array() {
                feedback.required_coverage = kinds
                    .iter()
                    .filter_map(|k| k.as_str().map(str::to_owned))
                    .collect();
            }
        }
        feedback.status = status.into();
        feedback.reason = args["reason"].as_str().unwrap().into();
        Ok(
            json!({"ok":true,"feedback":{"id":feedback.id,"status":feedback.status,"reason":feedback.reason,"evidence_call_id":feedback.evidence_call_id},"assessment_source":"model","runtime_verified":"actual user text and new tool provenance only; not relevance or correctness"}),
        )
    }

    pub fn workspace_changed(&mut self) {
        self.delivery_review = None;
        // A change may be unrelated. Preserve observations, flag their age, and
        // leave the relevance/retest decision to the executor.
        for check in &mut self.checks {
            check.workspace_changed_since_check = true;
            check.artifact_changed_since_check = !check.artifact_paths.is_empty();
        }
    }
    pub fn workspace_path_changed(&mut self, path: &str) {
        self.delivery_review = None;
        let path = std::path::Path::new(path);
        for check in &mut self.checks {
            check.workspace_changed_since_check = true;
            // A screenshot-only declaration cannot identify the tested source.
            check.artifact_changed_since_check |= (check.input_hashes.is_empty() && check.artifact_paths.iter().all(|p|std::path::Path::new(p).extension().and_then(|e|e.to_str()).is_some_and(|e|matches!(e,"png"|"jpg"|"jpeg"|"webp")))) || check.input_hashes.keys().chain(check.artifact_paths.iter()).any(|declared| {
                let declared = std::path::Path::new(declared);
                path.ancestors().any(|p| p.ends_with(declared)) || declared == path
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::Call;

    #[test]
    fn unfinished_execution_is_not_a_pass_and_status_retains_check_failures() {
        let mut ledger = Ledger::default();
        let mut check = args("probe");
        check["assessment"] = "passed".into();
        for state in ["running", "interrupted", "cancelled"] {
            let history = observation("probe", "command_status", &json!({"ok":true,"execution_state":state}).to_string());
            assert!(ledger.record(&check,&history).is_err());
        }
        let history=observation("probe","command_status",&json!({"ok":true,"exit_code":0,"execution_state":"completed",
            "check_results":{"checks":[{"id":"service","expected":"healthy","observed":"unhealthy","passed":false}],"errors":[]}}).to_string());
        assert!(ledger.record(&check,&history).is_err());
        check["assessment"]="failed".into();
        ledger.record(&check,&history).unwrap();
    }

    fn acceptance(visual: bool) -> Value {
        json!({"reason":"Implement all requested behavior, not only the smoke path","criteria":[
            {"id":"core","criterion":"real component behavior","criterion_source":"user","required_coverage":["behavior"]},
            {"id":"other","criterion":"other requested state","criterion_source":"user","required_coverage":if visual{vec!["visual"]}else{vec!["input"]}}
        ]})
    }

    #[test]
    fn requirements_and_result_candidates_are_explicit_without_authenticating_invented_results() {
        let mut ledger=Ledger::default(); let established=ledger.set_acceptance(&acceptance(false)).unwrap();
        assert_eq!(established["recording_requirements"]["required_for_these_ids"],json!(["artifact_paths","artifact_version"]));
        assert_eq!(established["recording_requirements"]["acceptance_ids"],json!(["core","other"]));
        assert!(established["recording_requirements"]["validation_required_for_effective_pass"].as_array().unwrap().contains(&json!("validation.bypassed")));
        let history=observation("measured","shell",&json!({"ok":true,"exit_code":0,
            "check_results":{"checks":[{"id":"negative","expected":1,"observed":0,"passed":false}],"errors":[]}}).to_string());
        assert_eq!(repair_hint(&history)["recent_observations"][0]["result_ids"],json!(["negative"]));
        let plain=observation("plain","shell",r#"{"ok":true,"exit_code":0}"#);
        assert_eq!(repair_hint(&plain)["recent_observations"][0]["result_ids"],json!([]));
        let mut note=args("measured"); note["assessment"]="passed".into(); note["result_id"]="invented".into();
        assert!(ledger.record(&note,&history).is_err()); note["result_id"]="negative".into();
        assert!(ledger.record(&note,&history).is_err()); assert!(ledger.checks.is_empty());
    }

    #[test]
    fn optional_execution_metadata_does_not_turn_legacy_evidence_into_a_new_observation() {
        let history = observation("old", "shell", r#"{"ok":true,"exit_code":0}"#);
        let mut ledger = Ledger::default();
        let mut check = args("old");
        check["assessment"] = "inconclusive".into();
        ledger.record(&check, &history).unwrap();
        let mut state = serde_json::to_value(ledger).unwrap();
        state["checks"][0]["evidence"].as_object_mut().unwrap().remove("execution_context");
        let mut restored: Ledger = serde_json::from_value(state).unwrap();
        check["assessment"] = "passed".into();
        assert!(restored.record(&check, &history).is_err());
        assert_eq!(restored.checks[0].assessment, "inconclusive");
    }

    #[test]
    fn acceptance_keeps_missing_criteria_distinct_from_passing_checks() {
        let mut ledger = Ledger::default();
        ledger.set_acceptance(&acceptance(false)).unwrap();
        let history = observation("good", "shell", r#"{"ok":true,"exit_code":0}"#);
        let mut check = args("good");
        check["id"] = "core".into();
        check["assessment"] = "passed".into();
        check["coverage"] = json!(["behavior"]);
        ledger.record(&check, &history).unwrap();
        let status = ledger.acceptance_status();
        assert_eq!(status[0]["status"], "passed");
        assert_eq!(status[1]["status"], "unverified");
        assert_eq!(ledger.unmet_acceptance().len(), 1);
        assert!(ledger.unmet_completion(&Default::default()).is_empty());
        assert_eq!(ledger.unmet_completion(&crate::config::CompletionChecks {acceptance:true,delivery_review:true}).len(),2);
        let failed = observation("bad", "shell", r#"{"ok":false,"exit_code":1}"#);
        check["evidence_call_id"] = "bad".into();
        assert!(ledger.record(&check, &failed).is_err());
    }

    #[test]
    fn standards_retain_basis_questions_and_revision_reasons_without_enabling_gates() {
        let mut ledger = Ledger::default();
        let mut criteria = acceptance(false);
        criteria["criteria"][0]["basis"] = "Reference map ref.json: object positions, independently authored".into();
        criteria["criteria"][0]["verification_plan"] = "Compare object coordinates and visibility; an omitted object must fail".into();
        criteria["criteria"][0]["open_questions"] = json!(["Confirm which reference revision the user requested"]);
        ledger.set_acceptance(&criteria).unwrap();
        let mut check = args("first");
        check["id"] = "core".into(); check["assessment"] = "passed".into();
        check["coverage"] = json!(["behavior"]);
        let history = observation("first", "shell", r#"{"ok":true,"exit_code":0}"#);
        ledger.record(&check, &history).unwrap();
        assert_eq!(ledger.acceptance_status()[0]["status"], "unresolved_expectation");
        assert!(ledger.unmet_completion(&Default::default()).is_empty());
        let restored: Ledger = serde_json::from_value(serde_json::to_value(&ledger).unwrap()).unwrap();
        assert_eq!(restored.acceptance_status()[0]["basis"], criteria["criteria"][0]["basis"]);
        assert_eq!(restored.progress_focus()["pending_criteria"][0]["open_questions"], criteria["criteria"][0]["open_questions"]);

        criteria["reason"] = "User's requested revision confirmed by the reference metadata".into();
        criteria["criteria"][0]["open_questions"] = json!([]);
        ledger.set_acceptance(&criteria).unwrap();
        assert_eq!(ledger.acceptance_status()[0]["status"], "stale");
        // Rewording the same observation does not validate the revised standard.
        ledger.record(&check, &history).unwrap();
        assert_eq!(ledger.acceptance_status()[0]["status"], "stale");
        check["evidence_call_id"] = "second".into();
        ledger.record(&check, &observation("second", "shell", r#"{"ok":true,"exit_code":0}"#)).unwrap();
        assert_eq!(ledger.acceptance_status()[0]["status"], "passed");
        for field in ["basis", "verification_plan"] {
            criteria["criteria"][0][field] = format!("Changed {field} after inspecting new independent evidence").into();
            ledger.set_acceptance(&criteria).unwrap();
            assert_eq!(ledger.acceptance_status()[0]["status"], "stale");
            check["evidence_call_id"] = field.into();
            ledger.record(&check, &observation(field, "shell", r#"{"ok":true,"exit_code":0}"#)).unwrap();
            assert_eq!(ledger.acceptance_status()[0]["status"], "passed");
        }
        let revision = ledger.acceptance_revision;
        ledger.set_acceptance(&criteria).unwrap();
        assert_eq!(ledger.acceptance_revision, revision);
        ledger.set_acceptance(&json!({"reason":"User replaced the task", "criteria":[]})).unwrap();
        let restored: Ledger = serde_json::from_value(serde_json::to_value(&ledger).unwrap()).unwrap();
        let last = restored.acceptance_history.last().unwrap();
        assert_eq!(last.reason, "User replaced the task");
        assert_eq!(last.previous[0].basis, criteria["criteria"][0]["basis"].as_str().unwrap());
        assert_eq!(restored.progress_focus()["recorded_criteria"], 0);
    }

    #[test]
    fn progress_preserves_a_discrepancy_despite_unrelated_passes_and_bounds_history() {
        let mut ledger: Ledger = serde_json::from_value(json!({"checks":[]})).unwrap();
        let mut criteria = acceptance(false);
        ledger.set_acceptance(&criteria).unwrap();
        let mut check = args("suspect");
        check["assessment"] = "inconclusive".into();
        check["observed"] = "End marker appears detached; compare the reference before closing".into();
        ledger.record(&check, &observation("suspect", "read_file", r#"{"ok":true,"text":"sampled positions"}"#)).unwrap();
        check["id"] = "other-pass".into(); check["assessment"] = "passed".into();
        check["evidence_call_id"] = "pass".into();
        ledger.record(&check, &observation("pass", "shell", r#"{"ok":true,"exit_code":0}"#)).unwrap();
        let focus = ledger.progress_focus();
        assert_eq!(focus["discrepancy_count"], 1);
        assert_eq!(focus["discrepancies"][0]["evidence_call_id"], "suspect");
        assert_eq!(focus["pending_criteria"][0]["basis_recorded"], false);
        assert!(ledger.unmet_completion(&Default::default()).is_empty());
        for i in 0..12 {
            criteria["reason"] = format!("Reference correction {i}").into();
            criteria["criteria"][0]["basis"] = format!("Reference version {i}").into();
            ledger.set_acceptance(&criteria).unwrap();
        }
        assert_eq!(ledger.acceptance_history.len(), 8);
        assert_eq!(ledger.acceptance_history.last().unwrap().reason, "Reference correction 11");
        assert!(ledger.context().unwrap().contains("Reference correction 11"));
        criteria["criteria"][0]["basis"] = "  ".into();
        assert!(ledger.set_acceptance(&criteria).is_err());
    }

    #[test]
    fn user_path_criterion_does_not_accept_controlled_or_unspecified_methods() {
        let mut ledger = Ledger::default();
        let mut criteria = acceptance(false);
        criteria["criteria"][0]["requires_user_path"] = true.into();
        ledger.set_acceptance(&criteria).unwrap();
        let history = observation("probe", "shell", r#"{"ok":true,"exit_code":0}"#);
        let mut check = args("probe");
        check["id"] = "core".into();
        check["assessment"] = "passed".into();
        check["coverage"] = json!(["input", "behavior"]);
        ledger.record(&check, &history).unwrap();
        assert_eq!(
            ledger.acceptance_status()[0]["status"],
            "insufficient_validation"
        );
        check["validation"] = json!({"method":"controlled","oracle":"independent contract fixture","bypassed":["request routing"]});
        ledger.record(&check, &history).unwrap();
        assert_eq!(
            ledger.acceptance_status()[0]["status"],
            "insufficient_validation"
        );
        check["validation"]["method"] = "user_path".into();
        ledger.record(&check, &history).unwrap();
        assert_eq!(
            ledger.acceptance_status()[0]["status"],
            "insufficient_validation"
        );
        check["validation"]["bypassed"] = json!([]);
        ledger.record(&check, &history).unwrap();
        // The declaration is model-authored: no inference about shell semantics.
        assert_eq!(ledger.acceptance_status()[0]["status"], "passed");
        let restored: Ledger =
            serde_json::from_value(serde_json::to_value(&ledger).unwrap()).unwrap();
        assert_eq!(restored.acceptance_status()[0]["status"], "passed");
        assert!(restored.unmet_completion(&Default::default()).is_empty());
        assert_eq!(
            restored.review_brief()["validation_evidence"][0]["validation"]["oracle"],
            "independent contract fixture"
        );
    }

    #[test]
    fn contradictory_user_path_is_limited_even_without_a_path_requirement() {
        let mut ledger = Ledger::default();
        ledger.set_acceptance(&acceptance(false)).unwrap();
        let mut check = args("probe");
        check["id"] = "core".into();
        check["assessment"] = "passed".into();
        check["coverage"] = json!(["behavior"]);
        check["validation"] = json!({"method":"user_path","oracle":"public entry contract",
            "bypassed":["state injected past the entry handler"]});
        let history = observation("probe", "shell", r#"{"ok":true,"exit_code":0}"#);
        ledger.record(&check, &history).unwrap();
        assert_eq!(ledger.acceptance_status()[0]["status"], "insufficient_validation");
        assert_eq!(ledger.checks[0].assessment, "passed"); // The local observation is retained.
        let restored: Ledger = serde_json::from_value(serde_json::to_value(&ledger).unwrap()).unwrap();
        assert_eq!(restored.acceptance_status()[0]["status"], "insufficient_validation");
        assert!(restored.unmet_completion(&Default::default()).is_empty());
        check["validation"]["method"] = "controlled".into();
        ledger.record(&check, &history).unwrap();
        assert_eq!(ledger.acceptance_status()[0]["status"], "passed");
        assert_eq!(ledger.acceptance_status()[0]["observed_scope"], check["scope"]);
    }

    #[test]
    fn progress_keeps_passed_scopes_and_assumptions_visible() {
        let mut ledger = Ledger::default();
        let mut criteria = acceptance(false);
        criteria["criteria"][1]["criterion_source"] = "assistant_assumption".into();
        for c in criteria["criteria"].as_array_mut().unwrap() {
            c["basis"] = "reference specification".into();
            c["verification_plan"] = "Compare the declared local outcome with the reference".into();
        }
        ledger.set_acceptance(&criteria).unwrap();
        for id in ["core", "other"] {
            let mut check = args(id);
            check["id"] = id.into();
            check["assessment"] = "passed".into();
            check["coverage"] = json!(["behavior", "input"]);
            check["scope"] = "isolated handler; assembled entry not exercised".into();
            check["validation"] = json!({"method":"controlled","oracle":"handler contract",
                "bypassed":["request routing"]});
            ledger.record(&check, &observation(id, "shell", r#"{"ok":true,"exit_code":0}"#)).unwrap();
        }
        let focus = ledger.progress_focus();
        assert_eq!(focus["pending_criteria_count"], 0);
        assert_eq!(focus["criteria"].as_array().unwrap().len(), 2);
        assert_eq!(focus["assistant_assumption_count"], 1);
        assert_eq!(focus["criteria"][0]["validation"]["bypassed"], json!(["request routing"]));
        assert_eq!(focus["criteria"][0]["observed_scope"], "isolated handler; assembled entry not exercised");
        assert_eq!(focus["criteria"][1]["criterion_source"], "assistant_assumption");
    }

    #[test]
    fn request_excerpts_are_bounded_user_text_and_exclude_summaries() {
        let ledger = Ledger::default();
        let mut summary = Message::text("user", "MODEL SUMMARY MUST NOT BECOME A USER REQUEST");
        summary.context_summary = true;
        let mut history = vec![Message::text("user", format!("原始要求{}保留末尾质量约束", "中".repeat(3000))), summary];
        history.push(Message::text("assistant", "model-chosen substitute"));
        for i in 0..7 { history.push(Message::text("user", format!("follow-up {i}"))); }
        let focus = ledger.progress_focus_for(&history);
        let excerpts = focus["user_request_excerpts"].as_array().unwrap();
        assert_eq!(excerpts.len(), 4);
        assert_eq!(focus["omitted_user_message_count"], 4);
        assert_eq!(excerpts[0]["truncated"], true);
        let first = excerpts[0]["text"].as_str().unwrap();
        assert!(first.starts_with("原始要求"));
        assert!(first.ends_with("保留末尾质量约束"));
        assert!(first.chars().count() < 1700);
        assert_eq!(excerpts[3]["text"], "follow-up 6");
        assert!(!focus.to_string().contains("MODEL SUMMARY"));
        assert!(!focus.to_string().contains("model-chosen substitute"));
        assert_eq!(ledger.progress_focus_for(&[])["user_request_excerpts"], json!([]));
    }

    #[test]
    fn validation_scope_rejects_incomplete_metadata_and_keeps_legacy_notes_valid() {
        let history = observation("probe", "shell", r#"{"ok":true,"exit_code":0}"#);
        let mut ledger = Ledger::default();
        let mut check = args("probe");
        ledger.record(&check, &history).unwrap();
        check["validation"] = json!({"method":"controlled","oracle":"contract"});
        assert!(ledger.record(&check, &history).is_err());
        check["validation"]["bypassed"] = json!([" "]);
        assert!(ledger.record(&check, &history).is_err());
        check["validation"]["bypassed"] = json!([]);
        ledger.record(&check, &history).unwrap();
        let restored: Ledger =
            serde_json::from_value(serde_json::to_value(&ledger).unwrap()).unwrap();
        assert!(restored.context().unwrap().contains("controlled"));
        assert!(restored.context().unwrap().contains("oracle"));
        ledger.set_acceptance(&acceptance(false)).unwrap();
        ledger.delivery_review = Some(json!({"accepted":true}));
        // Omitting the new false-by-default field is semantically unchanged.
        ledger.set_acceptance(&acceptance(false)).unwrap();
        assert!(ledger.delivery_review.is_some());
    }

    #[test]
    fn reviewer_must_read_declared_tests_and_images_and_current_versions() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        for path in ["source", "test", "screen", "reference"] {
            std::fs::write(root.as_path().join(path), path).unwrap();
        }
        let scope = json!({"source_paths":["source"],"test_paths":["test"],"screenshots":["screen"],
            "references":["reference"],"artifact_version":"v1","scenarios":["initial, 256x240, no input"]});
        let mut ledger = Ledger::default();
        ledger.set_acceptance(&acceptance(true)).unwrap();
        let verdict = json!({"verdict":"no_findings","findings":[],"coverage_gaps":[],"requirement_coverage":[{"criterion":"fixture behavior and screen","status":"covered","evidence_call_ids":["source","test","screen","reference"],"observation":"source:1, test:1 and screen/reference"}],"visual_status":"passed"}).to_string();
        let mut result = json!({"ok":true,"partial":false,"agent_id":"reviewer","answer":verdict,
            "observations":[{"tool":"read_file","call_id":"source","path":"source","sha256":crate::permissions::file_hash(&root.as_path().join("source")).unwrap()}]});
        assert_eq!(
            ledger.record_delivery_review(&result, root.as_path(), &scope)["accepted"],
            false
        );
        for path in ["test", "screen", "reference"] {
            result["observations"].as_array_mut().unwrap().push(json!({"tool":if path=="test"{"read_file"}else{"view_image"},
                "call_id":path,"path":path,"image_observed":path!="test","sha256":crate::permissions::file_hash(&root.as_path().join(path)).unwrap()}));
        }
        assert_eq!(
            ledger.record_delivery_review(&result, root.as_path(), &scope)["accepted"],
            true
        );
        // A textual reference is read as text, never forced through image input.
        let reference=result["observations"].as_array_mut().unwrap().last_mut().unwrap();
        reference["tool"]="read_file".into(); reference["image_observed"]=false.into();
        assert_eq!(ledger.record_delivery_review(&result,root.as_path(),&scope)["accepted"],true);
        result["partial"] = true.into();
        assert_eq!(
            ledger.record_delivery_review(&result, root.as_path(), &scope)["accepted"],
            false
        );
        result["partial"] = false.into();
        ledger.record_delivery_review(&result, root.as_path(), &scope);
        std::fs::write(root.as_path().join("screen"), "new build screenshot").unwrap();
        ledger.refresh_evidence(root.as_path());
        assert_eq!(ledger.delivery_review.as_ref().unwrap()["accepted"], false);
        let restored: Ledger =
            serde_json::from_str(&serde_json::to_string(&ledger).unwrap()).unwrap();
        assert!(!restored.unmet_acceptance().is_empty());
    }

    fn observation(id: &str, name: &str, text: &str) -> Vec<Message> {
        let call = Call {
            id: id.into(),
            name: name.into(),
            arguments: json!({"command":"check"}),
        };
        let mut m = Message::text("assistant", "");
        m.calls.push(call.clone());
        vec![m, Message::result(&call, text.to_owned())]
    }
    fn args(id: &str) -> Value {
        json!({"id":"roundtrip","scope":"current data converter","expected":"Specification: preserve empty values",
            "observed":"Empty values were dropped","assessment":"failed","evidence_call_id":id})
    }
    #[test]
    fn unrelated_docs_do_not_invalidate_declared_render_artifact() {
        let mut ledger = Ledger::default();
        let mut check = args("probe");
        check["assessment"] = "passed".into();
        check["artifact_paths"] = json!(["view.js"]);
        check["artifact_version"] = "v1".into();
        ledger
            .record(&check, &observation("probe", "shell", "alpha=0"))
            .unwrap();
        ledger.workspace_path_changed("/workspace/README.md");
        assert!(ledger.checks[0].workspace_changed_since_check);
        assert!(!ledger.checks[0].artifact_changed_since_check);
        ledger.workspace_path_changed("/workspace/view.js");
        assert!(ledger.checks[0].artifact_changed_since_check);
        check["artifact_version"] = "v2".into();
        check.as_object_mut().unwrap().remove("artifact_paths");
        ledger
            .record(&check, &observation("probe", "shell", "alpha=0"))
            .unwrap();
        assert_eq!(ledger.checks[0].artifact_paths, vec!["view.js"]);
        assert!(ledger.checks[0].artifact_changed_since_check);
        ledger
            .record(&check, &observation("probe", "shell", "new observation: alpha=0"))
            .unwrap();
        assert!(!ledger.checks[0].artifact_changed_since_check);
    }

    #[test]
    fn browser_assertions_and_source_endpoints_survive_recording_and_restart() {
        let temp=tempfile::tempdir().unwrap(); let canonical=temp.path().canonicalize().unwrap(); let root=canonical.as_path();
        std::fs::write(root.join("source.js"),"version one").unwrap();
        std::fs::write(root.join("capture.png"),"captured output").unwrap();
        let snapshot=crate::artifact_evidence::capture(root,&["source.js".into()]);
        let result=json!({"ok":true,
            "artifact_observation":{"before":snapshot,"after":snapshot},
            "check_results":{"checks":[{"id":"sample-0","expected":"ready","observed":"condition_met","passed":true}],"errors":[]},
            "page_freshness":{"status":"no_observed_change_since_navigation","loaded_version_verified":false}});
        let history=observation("browser-probe","browser",&result.to_string());
        let mut check=args("browser-probe");
        check["assessment"]="passed".into();check["artifact_paths"]=json!(["capture.png"]);
        check["artifact_version"]="v1".into();
        let mut ledger=Ledger::default();
        let recorded=ledger.record_in_workspace(&check,&history,root).unwrap();
        assert!(recorded["recorded"]["artifact_snapshot_errors"].is_null());
        assert!(ledger.checks[0].evidence.artifact_observation.is_some());
        assert_eq!(ledger.checks[0].input_hashes["source.js"],snapshot["source.js"].sha256.clone().unwrap());
        assert_eq!(ledger.checks[0].evidence.check_results.as_ref().unwrap().status(),"passed");
        let mut restored:Ledger=serde_json::from_value(serde_json::to_value(ledger).unwrap()).unwrap();
        std::fs::write(root.join("source.js"),"version two").unwrap();
        restored.record_in_workspace(&check,&history,root).unwrap();
        assert!(restored.checks[0].artifact_changed_since_check);
        assert_eq!(restored.checks[0].input_hashes["source.js"],snapshot["source.js"].sha256.clone().unwrap());
        let mut failed=result.clone();failed["check_results"]["checks"][0]["passed"]=false.into();
        failed["check_results"]["checks"][0]["observed"]="deadline".into();
        assert!(Ledger::default().record(&check,&observation("browser-probe","browser",&failed.to_string())).is_err());
        let mut stale=result;stale["page_freshness"]["status"]="declared_inputs_changed_since_navigation".into();
        let mut stale_ledger=Ledger::default();
        stale_ledger.record(&check,&observation("browser-probe","browser",&stale.to_string())).unwrap();
        assert!(stale_ledger.checks[0].artifact_changed_since_check);
    }

    async fn executed_observation(root: &std::path::Path, command: &str) -> Vec<Message> {
        let call = crate::protocol::Call { id: "executed".into(), name: "shell".into(),
            arguments: json!({"command":command,"timeout_seconds":5,"artifact_paths":["source.txt"]}) };
        let result = crate::tools::execute(root, &call).await.unwrap();
        let observation = Message::result(&call, result.to_string());
        let mut assistant = Message::text("assistant", "");
        assistant.calls.push(call);
        vec![assistant, observation]
    }

    #[tokio::test]
    async fn execution_hashes_cannot_be_attached_to_later_bytes_or_uncaptured_paths() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::write(root.join("source.txt"), "version 1").unwrap();
        let history = executed_observation(&root, "cat source.txt").await;
        std::fs::write(root.join("source.txt"), "version 2").unwrap();
        let mut ledger = Ledger::default();
        ledger.set_acceptance(&acceptance(false)).unwrap();
        let mut check = args("executed");
        check["id"] = "core".into(); check["assessment"] = "passed".into();
        check["artifact_version"] = "current".into(); check["coverage"] = json!(["behavior"]);
        let recorded = ledger.record_in_workspace(&check, &history, &root).unwrap();
        assert_eq!(recorded["artifact_association"], "execution_endpoints");
        assert_eq!(recorded["recorded"]["artifact_paths"], json!(["source.txt"]));
        assert_eq!(recorded["recorded"]["artifact_hashes"]["source.txt"], crate::tools::text_hash("version 1"));
        assert_eq!(ledger.acceptance_status()[0]["status"], "stale");
        assert!(ledger.unmet_completion(&Default::default()).is_empty());
        let mut restored: Ledger = serde_json::from_str(&serde_json::to_string(&ledger).unwrap()).unwrap();
        check["artifact_version"] = "renamed".into();
        restored.record_in_workspace(&check, &history, &root).unwrap();
        assert_eq!(restored.acceptance_status()[0]["status"], "stale");
        std::fs::write(root.join("other.txt"), "unobserved").unwrap();
        check["artifact_paths"] = json!(["other.txt"]);
        let result = restored.record_in_workspace(&check, &history, &root).unwrap();
        assert!(result["recorded"]["artifact_snapshot_errors"]["other.txt"].as_str().unwrap().contains("not declared"));
        assert_eq!(restored.acceptance_status()[0]["status"], "unverified");
    }

    #[tokio::test]
    async fn successful_command_with_mutated_inputs_does_not_pass_current_artifact_acceptance() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::write(root.join("source.txt"), "before").unwrap();
        let history = executed_observation(&root, "printf after > source.txt").await;
        let mut ledger = Ledger::default();
        ledger.set_acceptance(&acceptance(false)).unwrap();
        let mut check = args("executed");
        check["id"] = "core".into(); check["assessment"] = "passed".into();
        check["artifact_version"] = "after".into(); check["coverage"] = json!(["behavior"]);
        let result = ledger.record_in_workspace(&check, &history, &root).unwrap();
        assert!(result["recorded"]["artifact_snapshot_errors"]["source.txt"].as_str().unwrap().contains("changed"));
        assert_eq!(ledger.acceptance_status()[0]["status"], "unverified");
        let fresh = executed_observation(&root, "cat source.txt").await;
        ledger.record_in_workspace(&check, &fresh, &root).unwrap();
        assert_eq!(ledger.acceptance_status()[0]["status"], "passed");
    }

    #[test]
    fn optional_notes_track_declared_files_and_cannot_relabel_old_evidence_as_fresh() {
        for path in ["export.csv", "response.json", "settings.toml"] {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().canonicalize().unwrap();
            std::fs::write(root.join(path), "version 1").unwrap();
            let mut ledger = Ledger::default();
            let history = observation("check-v1", "shell", r#"{"ok":true,"exit_code":0}"#);
            let mut check = args("check-v1");
            check["assessment"] = "passed".into();
            check["artifact_paths"] = json!([path]);
            check["artifact_version"] = "v1".into();
            ledger.record_in_workspace(&check, &history, &root).unwrap();
            let first_hash = ledger.checks[0].artifact_hashes[path].clone();
            assert!(ledger.acceptance.is_empty());
            assert!(!ledger.checks[0].artifact_changed_since_check);
            // An edit outside agent tools is detected during the next record.
            std::fs::write(root.join(path), "version 2").unwrap();
            check["artifact_version"] = "renamed v2".into();
            ledger.record_in_workspace(&check, &history, &root).unwrap();
            assert!(ledger.checks[0].artifact_changed_since_check);
            assert_eq!(ledger.checks[0].artifact_hashes[path], first_hash);
            assert!(ledger.unmet_completion(&Default::default()).is_empty());
            let fresh = observation("check-v2", "shell", r#"{"ok":true,"exit_code":0}"#);
            check["evidence_call_id"] = "check-v2".into();
            ledger.record_in_workspace(&check, &fresh, &root).unwrap();
            assert!(!ledger.checks[0].artifact_changed_since_check);
            assert_ne!(ledger.checks[0].artifact_hashes[path], first_hash);
            // Persisted fingerprints also detect removal after restart.
            let mut restored: Ledger = serde_json::from_str(&serde_json::to_string(&ledger).unwrap()).unwrap();
            std::fs::remove_file(root.join(path)).unwrap();
            restored.refresh_evidence(&root);
            assert!(restored.checks[0].artifact_changed_since_check);
        }
    }

    #[test]
    fn invalid_snapshot_paths_do_not_replace_an_existing_note() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let history = observation("check", "shell", r#"{"ok":true,"exit_code":0}"#);
        let mut check = args("check");
        check["assessment"] = "passed".into();
        let mut ledger = Ledger::default();
        ledger.record_in_workspace(&check, &history, &root).unwrap();
        let before = serde_json::to_value(&ledger).unwrap();
        check["artifact_paths"] = json!(["missing.txt"]);
        assert!(ledger.record_in_workspace(&check, &history, &root).is_err());
        assert_eq!(serde_json::to_value(&ledger).unwrap(), before);
    }

    #[test]
    fn missing_artifact_can_be_recorded_as_a_failure_without_a_fingerprint_claim() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let history = observation("missing", "shell", r#"{"ok":false,"exit_code":1}"#);
        let mut check = args("missing");
        check["artifact_paths"] = json!(["missing.json"]);
        let mut ledger = Ledger::default();
        ledger.record_in_workspace(&check, &history, &root).unwrap();
        assert!(ledger.checks[0].artifact_hashes.is_empty());
        assert!(ledger.checks[0].artifact_snapshot_errors.contains_key("missing.json"));
        assert_eq!(ledger.checks[0].assessment, "failed");
    }
    #[test]
    fn old_pass_cannot_close_user_report_but_a_new_observation_with_reused_id_can() {
        let mut ledger = Ledger::default();
        let mut history = observation(
            "same",
            "shell",
            r#"{"ok":true,"stdout":"left=22; points=10"}"#,
        );
        let mut check = args("same");
        check["assessment"] = "passed".into();
        check["coverage"] = json!(["state"]);
        check["artifact_version"] = "original render-cache".into();
        ledger.record(&check, &history).unwrap();
        let id = ledger
            .note_feedback("Matched tiles are still visible", &history)
            .unwrap();
        history.push(Message::text("user", "Matched tiles are still visible"));
        let close = json!({"id":id,"status":"resolved","reason":"matched tile pixels disappeared","evidence_call_id":"same","check_id":"visual"});
        assert!(ledger.reconcile_feedback(&close, &history).is_err());
        assert_eq!(ledger.feedback[0].status, "pending");
        let restored: Ledger =
            serde_json::from_str(&serde_json::to_string(&ledger).unwrap()).unwrap();
        assert!(
            restored
                .context()
                .unwrap()
                .contains("Matched tiles are still visible")
        );
        history.extend(observation(
            "same",
            "shell",
            r#"{"ok":true,"stdout":"removed tile alpha=0; count=22"}"#,
        ));
        let mut visual = args("same");
        visual["id"] = "visual".into();
        visual["assessment"] = "passed".into();
        visual["coverage"] = json!(["visual"]);
        // A state probe alone is not visual evidence, even when review_kind is omitted.
        assert!(ledger.record(&visual, &history).is_err());
        let mut frame = observation("frame", "view_image", r#"{"ok":true}"#);
        frame[1].images.push(crate::protocol::Attachment { name: "frame.png".into(), mime: "image/png".into(), base64: "fixture".into() });
        history.extend(frame);
        visual["evidence_call_ids"] = json!(["frame"]);
        visual["artifact_paths"] = json!(["frame.png"]);
        visual["artifact_version"] = "after removal".into();
        ledger.record(&visual, &history).unwrap();
        ledger.reconcile_feedback(&close, &history).unwrap();
        assert_eq!(ledger.feedback[0].status, "resolved");
        assert_eq!(ledger.checks[0].coverage, vec!["state"]);
    }

    #[test]
    fn compacted_old_evidence_and_self_authored_notes_cannot_close_feedback() {
        let mut ledger = Ledger::default();
        let history = observation("old", "shell", "state only passed");
        ledger.record(&args("old"), &history).unwrap();
        let id = ledger
            .note_feedback("visual removal failed", &history)
            .unwrap();
        for (call, name, text) in [
            ("old", "shell", "state only passed"),
            ("new", "record_check", "passed"),
        ] {
            assert!(ledger.reconcile_feedback(&json!({"id":id,"status":"not_reproduced","reason":"probe","evidence_call_id":call}),&observation(call,name,text)).is_err());
        }
        assert_eq!(ledger.feedback[0].status, "pending");
    }
    #[test]
    fn records_real_result_without_interpreting_exit_status() {
        let mut ledger = Ledger::default();
        let history = observation(
            "test",
            "shell",
            r#"{"ok":true,"exit_code":0,"stdout":"roundtrip lost empty values"}"#,
        );
        let r = ledger.record(&args("test"), &history).unwrap();
        assert_eq!(r["recorded"]["assessment"], "failed");
        assert_eq!(r["recorded"]["evidence"]["exit_code"], 0);
        let restored: Ledger =
            serde_json::from_str(&serde_json::to_string(&ledger).unwrap()).unwrap();
        assert!(
            restored
                .context()
                .unwrap()
                .contains("Empty values were dropped")
        );
        assert!(Ledger::default().context().is_none());
    }
    #[test]
    fn explicit_report_failures_cannot_be_registered_as_passes_after_exit_zero() {
        let report = json!({"checks":[
            {"id":"roundtrip","expected":2,"observed":1,"passed":false},
            {"id":"boot","expected":true,"observed":true,"passed":true}
        ],"errors":[]});
        let history = observation("probe", "shell", &json!({"ok":true,"exit_code":0,"check_results":report}).to_string());
        let mut ledger = Ledger::default();
        let mut check = args("probe"); check["assessment"] = "passed".into();
        assert!(ledger.record(&check, &history).unwrap_err().to_string().contains("failed checks"));
        assert!(ledger.checks.is_empty());
        check["result_id"] = "roundtrip".into();
        assert!(ledger.record(&check, &history).is_err());
        check["result_id"] = "invented".into();
        assert!(ledger.record(&check, &history).is_err());
        check["result_id"] = "boot".into(); check["id"] = "boot-only".into();
        let saved = ledger.record(&check, &history).unwrap();
        assert_eq!(saved["recorded"]["result_id"], "boot");
        check["id"] = "roundtrip".into(); check["result_id"] = "roundtrip".into(); check["assessment"] = "failed".into();
        ledger.record(&check, &history).unwrap();
        let restored: Ledger = serde_json::from_value(serde_json::to_value(&ledger).unwrap()).unwrap();
        assert_eq!(restored.checks[1].evidence.check_results.as_ref().unwrap().checks[0].observed, 1);
        let invalid = observation("invalid", "shell", &json!({"ok":true,"exit_code":0,
            "check_results":{"checks":[],"errors":["malformed result"]}}).to_string());
        check["evidence_call_id"] = "invalid".into(); check["assessment"] = "passed".into();
        check.as_object_mut().unwrap().remove("result_id");
        assert!(ledger.record(&check, &invalid).unwrap_err().to_string().contains("invalid"));
    }

    #[test]
    fn changing_failure_explanation_or_evidence_order_needs_an_additional_observation() {
        let mut ledger = Ledger::default();
        let mut history = observation("old-reference", "read_file", "reference before test");
        history.extend(observation("old-driver", "read_file", "driver before test"));
        history.extend(observation("probe", "shell", r#"{"ok":true,"exit_code":0}"#));
        let mut check = args("probe");
        check["evidence_call_ids"] = json!(["old-reference", "old-driver"]);
        ledger.record(&check, &history).unwrap();
        check["assessment"] = "passed".into();
        check["observed"] = "Probably a driver problem".into();
        assert!(ledger.record(&check, &history).is_err());
        check["evidence_call_ids"] = json!(["old-driver", "old-reference"]);
        assert!(ledger.record(&check, &history).is_err());
        assert_eq!(ledger.checks[0].assessment, "failed");
        history.extend(observation("comparison", "shell", r#"{"ok":true,"exit_code":0,"stdout":"distinguishing comparison"}"#));
        check["evidence_call_ids"] = json!(["old-reference", "comparison"]);
        ledger.record(&check, &history).unwrap();
        assert_eq!(ledger.checks[0].assessment, "passed");
    }

    #[test]
    fn reordering_supporting_observations_cannot_refresh_an_old_artifact_hash() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().canonicalize().unwrap();
        std::fs::write(path.join("source.txt"), "v1").unwrap();
        let mut history = observation("probe", "shell", r#"{"ok":true,"exit_code":0}"#);
        history.extend(observation("a", "read_file", "first observation"));
        history.extend(observation("b", "read_file", "second observation"));
        let mut check = args("probe"); check["assessment"] = "passed".into();
        check["artifact_paths"] = json!(["source.txt"]); check["artifact_version"] = "v1".into();
        check["evidence_call_ids"] = json!(["a", "b"]);
        let mut ledger = Ledger::default();
        ledger.record_in_workspace(&check, &history, &path).unwrap();
        let old_hash = ledger.checks[0].artifact_hashes.clone();
        std::fs::write(path.join("source.txt"), "v2").unwrap();
        check["evidence_call_ids"] = json!(["b", "a"]); check["artifact_version"] = "renamed-v2".into();
        ledger.record_in_workspace(&check, &history, &path).unwrap();
        assert_eq!(ledger.checks[0].artifact_hashes, old_hash);
        assert!(ledger.checks[0].artifact_changed_since_check);
    }
    #[test]
    fn rejects_missing_pending_and_self_authored_evidence_without_mutation() {
        let mut ledger = Ledger::default();
        assert!(ledger.record(&args("missing"), &[]).is_err());
        let h = observation("pending", "shell", "{}");
        assert!(ledger.record(&args("pending"), &h[..1]).is_err());
        for name in ["record_check", "update_plan", "memory_read"] {
            assert!(
                ledger
                    .record(&args("notes"), &observation("notes", name, "{}"))
                    .is_err()
            );
        }
        assert!(ledger.context().is_none());
    }
    #[test]
    fn repeated_criterion_is_tracked_despite_different_output_and_duplicate_notes_do_not_count() {
        let mut ledger = Ledger::default();
        for n in 1..=3 {
            let history = observation(
                "reused",
                "shell",
                &format!(r#"{{"ok":true,"stdout":"attempt {n}: still missing values"}}"#),
            );
            let r = ledger.record(&args("reused"), &history).unwrap();
            assert_eq!(r["recorded"]["consecutive_nonpasses"], n);
            let duplicate = ledger.record(&args("reused"), &history).unwrap();
            assert_eq!(duplicate["recorded"]["consecutive_nonpasses"], n);
            if n == 3 {
                assert!(
                    r["attention"]
                        .as_str()
                        .unwrap()
                        .contains("controlled experiment")
                );
            }
        }
    }
    #[test]
    fn reused_ids_link_latest_completed_result_and_keep_prior_assessment() {
        let mut ledger = Ledger::default();
        let mut history = observation("same", "shell", "old failure");
        ledger.record(&args("same"), &history).unwrap();
        history.extend(observation("same", "shell", "new roundtrip result"));
        let mut a = args("same");
        a["assessment"] = "passed".into();
        a["observed"] = "All specified fields retained".into();
        let r = ledger.record(&a, &history).unwrap();
        assert_eq!(
            r["recorded"]["evidence"]["result_excerpt"],
            "new roundtrip result"
        );
        assert_eq!(r["recorded"]["previous"]["assessment"], "failed");
        assert_eq!(r["recorded"]["consecutive_nonpasses"], 0);
    }
    #[test]
    fn changes_flag_prior_evidence_without_forcing_irrelevant_retests() {
        let mut ledger = Ledger::default();
        let history = observation("read", "read_file", "snapshot");
        ledger.record(&args("read"), &history).unwrap();
        ledger.workspace_changed();
        let r = ledger.record(&args("read"), &history).unwrap();
        assert_eq!(r["recorded"]["workspace_changed_since_check"], true);
        assert_eq!(r["recorded"]["assessment"], "failed");
    }

    #[test]
    fn capacity_error_keeps_old_failures_and_existing_checks_remain_updateable() {
        let mut ledger = Ledger::default();
        let history = observation("read", "read_file", "observed output");
        for n in 0..LIMIT {
            let mut a = args("read");
            a["id"] = format!("criterion-{n}").into();
            ledger.record(&a, &history).unwrap();
        }
        let before = ledger.context();
        assert!(ledger.record(&args("read"), &history).is_err());
        assert_eq!(ledger.context(), before);
        let mut a = args("read");
        a["id"] = "criterion-0".into();
        a["assessment"] = "inconclusive".into();
        ledger.record(&a, &history).unwrap();
        assert_eq!(ledger.checks.len(), LIMIT);
        assert_eq!(ledger.checks[1].assessment, "failed");
    }
    #[test]
    fn visual_review_rejects_metadata_and_accepts_linked_frames_with_version() {
        let mut ledger = Ledger::default();
        let mut check = args("decode");
        check["assessment"] = "passed".into();
        check["review_kind"] = "visual_review".into();
        check["criterion_source"] = "assistant_assumption".into();
        check["coverage"] = json!(["visual"]);
        check["artifact_paths"] = json!(["final.mp4"]);
        check["artifact_version"] = "sha256:final".into();
        let mut history = observation(
            "decode",
            "shell",
            r#"{"ok":true,"exit_code":0,"stdout":"1080x1440; decoded"}"#,
        );
        assert!(
            ledger
                .record(&check, &history)
                .unwrap_err()
                .to_string()
                .contains("image-bearing")
        );
        let mut image = observation("frame", "view_image", r#"{"ok":true}"#);
        image[1].images.push(crate::protocol::Attachment {
            name: "frame.png".into(),
            mime: "image/png".into(),
            base64: "fixture".into(),
        });
        history.extend(image);
        check["evidence_call_ids"] = json!(["decode", "frame", "frame"]);
        let result = ledger.record(&check, &history).unwrap();
        assert_eq!(
            result["recorded"]["supporting_evidence"]
                .as_array()
                .unwrap()
                .len(),
            1
        );
        assert_eq!(
            result["recorded"]["criterion_source"],
            "assistant_assumption"
        );
        check.as_object_mut().unwrap().remove("artifact_version");
        assert!(ledger.record(&check, &history).is_err());
    }
    #[test]
    fn all_supporting_observations_need_real_provenance_and_legacy_state_still_loads() {
        let mut ledger = Ledger::default();
        let mut check = args("real");
        let mut history = observation("real", "shell", r#"{"ok":true}"#);
        check["evidence_call_ids"] = json!(["invented"]);
        assert!(ledger.record(&check, &history).is_err());
        history.extend(observation("note", "memory_write", r#"{"ok":true}"#));
        check["evidence_call_ids"] = json!(["note"]);
        assert!(ledger.record(&check, &history).is_err());
        check.as_object_mut().unwrap().remove("evidence_call_ids");
        ledger.record(&check, &history).unwrap();
        let mut legacy = serde_json::to_value(&ledger).unwrap();
        for field in ["supporting_evidence", "criterion_source", "review_kind"] {
            legacy["checks"][0].as_object_mut().unwrap().remove(field);
        }
        let restored: Ledger = serde_json::from_value(legacy).unwrap();
        assert_eq!(restored.checks.len(), 1);
    }
    #[test]
    fn fresh_supporting_evidence_can_close_feedback_but_reused_stale_records_cannot() {
        let mut ledger = Ledger::default();
        let mut history = observation("primary", "shell", r#"{"ok":true,"stdout":"old"}"#);
        let id = ledger.note_feedback("Layout is crowded", &history).unwrap();
        history.push(Message::text("user", "Layout is crowded"));
        history.extend(observation(
            "fresh",
            "shell",
            r#"{"ok":true,"stdout":"new comparison"}"#,
        ));
        let mut check = args("primary");
        check["assessment"] = "passed".into();
        check["evidence_call_ids"] = json!(["fresh"]);
        ledger.record(&check, &history).unwrap();
        let close = json!({"id":id,"status":"resolved","reason":"relevant comparison","evidence_call_id":"fresh","check_id":"roundtrip"});
        // A later reused call ID must not authenticate a different result as the recorded result.
        let mut reused = history.clone();
        reused.extend(observation(
            "fresh",
            "shell",
            r#"{"ok":true,"stdout":"different"}"#,
        ));
        assert!(ledger.reconcile_feedback(&close, &reused).is_err());
        ledger.reconcile_feedback(&close, &history).unwrap();
        let restored: Ledger =
            serde_json::from_str(&serde_json::to_string(&ledger).unwrap()).unwrap();
        assert_eq!(restored.checks[0].supporting_evidence.len(), 1);
    }
    #[test]
    fn environment_limits_and_uncovered_cases_do_not_masquerade_as_bypasses() {
        let history=observation("probe","browser",r#"{"ok":true}"#);
        let mut ledger=Ledger::default();
        let mut standards=acceptance(false);
        standards["criteria"][0]["requires_user_path"]=true.into();
        ledger.set_acceptance(&standards).unwrap();
        let mut check=args("probe");check["id"]="core".into();check["assessment"]="passed".into();
        check["coverage"]=json!(["behavior"]);
        check["validation"]=json!({"method":"user_path","oracle":"normal entry produces the required state","bypassed":[],"limitations":["emulated CSS viewport; no physical device"]});
        let output=ledger.record(&check,&history).unwrap();
        assert_eq!(output["acceptance_status"][0]["status"],"passed");
        assert_eq!(output["delivery_summary"]["effective_passes"],1);
        check["validation"]["uncovered"]=json!(["required second state remains unobserved"]);
        let output=ledger.record(&check,&history).unwrap();
        assert_eq!(output["recorded"]["assessment"],"passed");
        assert_eq!(output["delivery_summary"]["effective_passes"],0);
        assert_eq!(output["acceptance_status"][0]["status"],"insufficient_coverage");
        assert!(ledger.context().unwrap().contains("not raw local passed counts"));
        check["validation"]["uncovered"]=json!([]);
        check["validation"]["bypassed"]=json!(["direct state injection bypassed ordinary input"]);
        let output=ledger.record(&check,&history).unwrap();
        assert_eq!(output["acceptance_status"][0]["status"],"insufficient_validation");
    }

    #[test]
    fn scoped_visual_evidence_rejects_clipping_and_requires_every_material_state() {
        let mut ledger=Ledger::default();
        ledger.set_acceptance(&json!({"reason":"Preserve whole target and both required states","criteria":[{
            "id":"visual","criterion":"Entire panel in narrow and wide states","criterion_source":"user",
            "required_coverage":["visual"],"required_observations":["narrow","wide"]}]})).unwrap();
        let mut check=args("screen");check["id"]="visual".into();check["assessment"]="passed".into();
        check["coverage"]=json!(["visual"]);check["artifact_paths"]=json!(["panel.png"]);check["artifact_version"]="fixture".into();
        check["observations"]=json!([{"id":"narrow","subject":"whole panel","state":"open","environment":"390x844 DPR 2 emulation",
            "extent":"complete","evidence_call_id":"screen","image_index":0,"selector":"#panel","missing":[]}]);
        let make_history=|coverage:&str,occlusion:&str,changed:bool| {
            let mut h=observation("screen","browser",&json!({"ok":true,"frame_observations":[{
                "geometry_changed":changed,"scope":"viewport","targets":[{"selector":"#panel","geometric_coverage":coverage,"occlusion":occlusion}]}]}).to_string());
            h[1].images.push(crate::protocol::Attachment{name:"panel.png".into(),mime:"image/png".into(),base64:"fixture".into()});h
        };
        for (geometry,occlusion,changed) in [("partial","clear_at_samples",false),("missing","not_sampled",false),("complete","occluded_at_samples",false),("complete","clear_at_samples",true)] {
            assert!(ledger.record(&check,&make_history(geometry,occlusion,changed)).unwrap_err().to_string().contains("contradicts"));
            assert!(ledger.checks.is_empty());
        }
        let mut history=make_history("complete","clear_at_samples",false);
        let output=ledger.record(&check,&history).unwrap();
        assert_eq!(output["acceptance_status"][0]["status"],"insufficient_observation");
        let mut wide_history=make_history("complete","clear_at_samples",false);
        wide_history[0].calls[0].id="wide-screen".into();wide_history[1].call_id=Some("wide-screen".into());
        history.extend(wide_history);
        check["evidence_call_ids"]=json!(["wide-screen"]);
        let mut wide=check["observations"][0].clone();wide["id"]="wide".into();wide["environment"]="wide viewport".into();
        wide["evidence_call_id"]="wide-screen".into();
        check["observations"].as_array_mut().unwrap().push(wide);
        assert_eq!(ledger.record(&check,&history).unwrap()["acceptance_status"][0]["status"],"passed");
        check["observations"][1]["image_index"]=1.into();
        assert!(ledger.record(&check,&history).unwrap_err().to_string().contains("actual image"));
        check["observations"][1]["image_index"]=0.into();
        check["observations"][1]["selector"]="#not-measured".into();
        assert_eq!(ledger.record(&check,&history).unwrap()["acceptance_status"][0]["status"],"insufficient_observation");
        let restored:Ledger=serde_json::from_value(serde_json::to_value(&ledger).unwrap()).unwrap();
        assert_eq!(restored.acceptance_status()[0]["status"],"insufficient_observation");
    }

    #[test]
    fn requested_fidelity_needs_a_linked_reference_comparison_beyond_functional_success() {
        let mut ledger=Ledger::default();
        let mut standard=acceptance(false);standard["criteria"][0]["requires_reference_comparison"]=true.into();
        ledger.set_acceptance(&standard).unwrap();
        let mut history=observation("artifact","browser",r#"{"ok":true,"value":"functional path reached end"}"#);
        history.extend(observation("reference","web_fetch",r#"{"ok":true,"text":"independent expected measurements"}"#));
        let mut check=args("artifact");check["id"]="core".into();check["assessment"]="passed".into();
        check["coverage"]=json!(["behavior"]);
        assert_eq!(ledger.record(&check,&history).unwrap()["acceptance_status"][0]["status"],"insufficient_reference");
        check["validation"]=json!({"method":"controlled","oracle":"independent measurements","bypassed":[],"reference_comparison":{
            "reference_call_id":"reference","artifact_call_id":"artifact","property":"requested timing and geometry",
            "conditions":"same inputs, units, scale and sampling interval; stated numerical tolerance",
            "expected":"independent expected outcome","observed":"measured matching outcome","assessment":"matched"}});
        assert!(ledger.record(&check,&history).unwrap_err().to_string().contains("linked"));
        check["evidence_call_ids"]=json!(["reference"]);
        assert_eq!(ledger.record(&check,&history).unwrap()["acceptance_status"][0]["status"],"passed");
        check["validation"]["reference_comparison"]["assessment"]="different".into();
        assert!(ledger.record(&check,&history).unwrap_err().to_string().contains("mismatch"));
        check["assessment"]="failed".into();ledger.record(&check,&history).unwrap();
        assert_eq!(ledger.acceptance_status()[0]["status"],"failed");
    }

    #[test]
    fn restoring_derived_capture_metadata_does_not_refresh_an_old_failed_observation() {
        let mut history=observation("screen","browser",r#"{"ok":true,"frame_observations":[{"scope":"viewport","targets":[]}]}"#);
        history[1].images.push(crate::protocol::Attachment{name:"screen.png".into(),mime:"image/png".into(),base64:"fixture".into()});
        let mut ledger=Ledger::default();let mut check=args("screen");
        check["assessment"]="inconclusive".into();ledger.record(&check,&history).unwrap();
        let mut state=serde_json::to_value(&ledger).unwrap();
        state["checks"][0]["evidence"].as_object_mut().unwrap().remove("image_observations");
        let mut restored:Ledger=serde_json::from_value(state).unwrap();
        check["assessment"]="passed".into();
        assert!(restored.record(&check,&history).unwrap_err().to_string().contains("additional completed evidence"));
    }

    #[test]
    fn partial_local_pass_cannot_close_feedback_for_a_still_uncovered_requirement() {
        let mut ledger=Ledger::default();
        ledger.set_acceptance(&json!({"reason":"Both required cases matter","criteria":[{"id":"core",
            "criterion":"both ordinary input cases","criterion_source":"user","required_coverage":["behavior"],
            "required_observations":["first","second"]}]})).unwrap();
        let mut history=vec![Message::text("user","The second case is still broken")];
        let feedback=ledger.note_feedback("The second case is still broken",&history).unwrap();
        history.extend(observation("fresh","shell",r#"{"ok":true,"exit_code":0}"#));
        let mut check=args("fresh");check["id"]="core".into();check["assessment"]="passed".into();check["coverage"]=json!(["behavior"]);
        check["observations"]=json!([{"id":"first","subject":"first case","state":"completed","environment":"fixture",
            "extent":"complete","evidence_call_id":"fresh","missing":[]}]);
        ledger.record(&check,&history).unwrap();
        let close=json!({"id":feedback,"status":"resolved","reason":"all required cases checked","evidence_call_id":"fresh","check_id":"core"});
        assert!(ledger.reconcile_feedback(&close,&history).is_err());
        let mut second=check["observations"][0].clone();second["id"]="second".into();second["subject"]="second case".into();
        check["observations"].as_array_mut().unwrap().push(second);
        ledger.record(&check,&history).unwrap();ledger.reconcile_feedback(&close,&history).unwrap();
    }

}

#[cfg(test)]
mod general_evidence_tests {
    use super::*;
    use crate::protocol::{Call, Message};
    fn probe(id:&str, text:&str)->(Call,Message,Vec<Message>) {
        let call=Call{id:id.into(),name:"shell".into(),arguments:json!({"command":"probe","timeout_seconds":1})};
        let result=Message::result(&call,json!({"ok":true,"exit_code":0,"stdout":text}).to_string());
        let mut request=Message::text("assistant","");request.calls.push(call.clone());
        (call,result.clone(),vec![request,result])
    }
    fn note(id:&str)->Value {json!({"id":"result","scope":"independent roundtrip","expected":"preserve bytes","observed":"preserved","assessment":"passed","evidence_call_id":id})}
    #[test]
    fn indexed_observations_survive_pruning_and_restart_without_refreshing_time() {
        let (call,result,history)=probe("original","observed");let mut ledger=Ledger::default();
        ledger.observe_evidence(&call,&result,Some("a".repeat(64)));
        let time=ledger.evidence_index["original"].observed_at_ms;
        let mut restored:Ledger=serde_json::from_value(serde_json::to_value(ledger).unwrap()).unwrap();
        let mut pruned=history.clone();pruned[1].text=json!({"tool_output_pruned":true,"original_result_sha256":crate::tools::text_hash(&result.text)}).to_string();
        assert_eq!(restored.record(&note("original"),&pruned).unwrap()["recorded"]["evidence"]["observed_at_ms"],json!(time));
        assert!(restored.record(&note("original"),&[]).is_ok());
        pruned[1].text=json!({"tool_output_pruned":true,"original_result_sha256":"wrong"}).to_string();
        assert!(restored.record(&note("original"),&pruned).is_err());
        let (_,_,reused)=probe("original","new outcome");
        assert_ne!(restored.resolve("original",&reused).unwrap().0.result_sha256,crate::tools::text_hash(&result.text));
    }
    #[test]
    fn failed_note_is_a_repairable_draft_and_never_a_pass() {
        let temp=tempfile::tempdir().unwrap();let (_,_,history)=probe("probe","actual");let mut ledger=Ledger::default();
        let mut args=note("probe");args.as_object_mut().unwrap().remove("observed");
        assert_eq!(ledger.try_record(&args,&history,temp.path())["draft"]["status"],"unverified");
        assert!(ledger.checks.is_empty());assert_eq!(ledger.drafts.len(),1);
        assert_eq!(ledger.try_record(&note("probe"),&history,temp.path())["ok"],true);assert!(ledger.drafts.is_empty());
        assert!(ledger.unmet_completion(&Default::default()).is_empty());
    }
    #[test]
    fn fidelity_and_removed_requirements_remain_visible_across_task_types() {
        for quote in ["Match the reference design","Preserve document layout","Match timing behavior","Keep compatibility"] {
            let mut ledger=Ledger::default();
            ledger.set_acceptance(&json!({"reason":"Original contract","criteria":[{"id":"quality","criterion":"Plausible approximation","criterion_source":"user","required_coverage":["behavior"],"source_requirement":{"request_id":"user-1","quote":quote,"interpretation":"direct","comparison":"exact"}}]})).unwrap();
            assert!(ledger.acceptance[0].requires_reference_comparison);
            let mut weaker=json!({"reason":"Only smoke behavior matched","criteria":[{"id":"quality","criterion":"Works locally","criterion_source":"user","required_coverage":["behavior"],"source_requirement":{"request_id":"user-1","quote":quote,"interpretation":"direct","comparison":"property"}}]});
            ledger.set_acceptance(&weaker).unwrap();assert!(ledger.acceptance[0].requires_reference_comparison);
            assert_eq!(ledger.acceptance_status()[0]["status"],"unresolved_deviation");
            weaker["criteria"]=json!([]);
            ledger.set_acceptance(&json!({"reason":"Functional smoke passed","criteria":[]})).unwrap();
            assert_eq!(ledger.delivery_summary()["unmapped_requirements"].as_array().unwrap().len(),1);
            assert!(ledger.unmet_completion(&Default::default()).is_empty());
        }
    }
    #[test]
    fn changing_source_invalidates_screenshot_even_when_image_is_unchanged() {
        let directory=tempfile::tempdir().unwrap();let temp=directory.path().canonicalize().unwrap();std::fs::write(temp.join("app.js"),"v1").unwrap();std::fs::write(temp.as_path().join("frame.png"),"frame").unwrap();
        let (_,_,history)=probe("probe","rendered v1");let mut ledger=Ledger::default();
        let mut args=note("probe");args["artifact_paths"]=json!(["frame.png"]);args["input_paths"]=json!(["app.js"]);args["artifact_version"]="v1".into();
        ledger.record_in_workspace(&args,&history,temp.as_path()).unwrap();
        ledger.workspace_path_changed(&temp.as_path().join("README.md").to_string_lossy());assert!(!ledger.checks[0].artifact_changed_since_check);
        std::fs::write(temp.as_path().join("app.js"),"v2").unwrap();ledger.refresh_evidence(temp.as_path());assert!(ledger.checks[0].artifact_changed_since_check);
        assert_eq!(std::fs::read_to_string(temp.as_path().join("frame.png")).unwrap(),"frame");
        args["input_paths"]=json!(["missing"]);assert!(ledger.record_in_workspace(&args,&history,temp.as_path()).is_err());assert!(ledger.checks[0].artifact_changed_since_check);
    }
    #[test]
    fn feedback_reconciliation_uses_indexed_chronology_after_compaction() {
        let mut ledger=Ledger::default();let (old,old_result,old_history)=probe("old","before report");
        ledger.observe_evidence(&old,&old_result,None);
        let feedback=ledger.note_feedback("Data still lost",&old_history).unwrap();
        let args=json!({"id":feedback,"status":"resolved","reason":"Observed corrected roundtrip","check_id":"result","evidence_call_id":"old"});
        assert!(ledger.reconcile_feedback(&args,&[]).is_err());
        let (new,new_result,_)=probe("new","after report");ledger.observe_evidence(&new,&new_result,None);ledger.record(&note("new"),&[]).unwrap();
        let mut fixed=args;fixed["evidence_call_id"]="new".into();assert_eq!(ledger.reconcile_feedback(&fixed,&[]).unwrap()["feedback"]["status"],"resolved");
    }

}

#[cfg(test)]
mod receipt_tests {
    use super::*;

    #[test]
    fn failed_receipt_keeps_repair_facts_and_durable_arguments_without_promoting_a_pass() {
        let temp=tempfile::tempdir().unwrap(); let mut ledger=Ledger::default();
        let args=json!({"id":"criterion","scope":"source behavior","expected":"observed outcome",
            "observed":"probe returned","assessment":"passed","evidence_call_id":"missing",
            "validation":{"method":"controlled","oracle":"independent expectation","bypassed":[]},
            "bypassed":["opaque argument ".repeat(500)]});
        let mut original=ledger.try_record(&args,&[],temp.path());
        assert_eq!(original["ok"],false); assert!(ledger.checks.is_empty());
        let saved=ledger.read_check(&json!({"id":"criterion","max_chars":16000}));
        let saved:Value=serde_json::from_str(saved["text"].as_str().unwrap()).unwrap();
        assert_eq!(saved["draft"]["arguments"],args);
        original["repair"]=json!({"recent_observations":[{"evidence_call_id":"old","result_ids":[],"input_paths_rule":"unchanged captured paths only"},
            {"evidence_call_id":"other","result_ids":["negative"],"input_paths_rule":"unchanged captured paths only"}]});
        let before=original.clone(); let projected=model_result("record_check",&original,"original-output").unwrap();
        assert_eq!(original,before); assert_eq!(projected["ok"],false);
        assert_eq!(projected["draft"]["status"],"unverified"); assert!(projected["draft"].get("arguments").is_none());
        assert_eq!(projected["draft"]["id"],"criterion"); assert_eq!(projected["error"],original["error"]);
        assert_eq!(projected["argument_feedback"],original["argument_feedback"]);
        assert_eq!(projected["repair"]["recent_observations"][1]["result_ids"],json!(["negative"]));
        assert_eq!(projected["repair"]["input_paths_rule"],"unchanged captured paths only");
        assert_eq!(projected["details"]["original_result_sha256"],crate::tools::text_hash(&original.to_string()));
        assert_eq!(Some(projected),model_result("record_check",&original,"original-output"));
        assert!(ledger.checks.is_empty());
    }

    #[test]
    fn compact_receipt_preserves_failures_scope_and_original_result() {
        let original = json!({"ok":true,"recorded":{"id":"scene","assessment":"passed",
            "observed":"Partial view only","artifact_changed_since_check":true,
            "observations":[{"id":"mobile","geometry_status":"unknown","extent":"partial","missing":["footer"]}],
            "validation":{"method":"controlled","bypassed":["normal navigation"],"uncovered":["physical device"]},
            "evidence":{"call_id":"capture","result_sha256":"original-hash","output_id":"original-observation",
                "result_excerpt":"sample ".repeat(300),"image_observations":[{"targets":"geometry ".repeat(3000)}],
                "artifact_observation":{"before":{"app.html":"hash"},"after":{"app.html":"hash"}}}},
            "acceptance_status":[{"id":"scene","status":"insufficient_observation","criterion":"Requested full view",
                "source_requirement":{"request_id":"user-1","quote":"完整显示","comparison":"exact"},
                "required_observations":["desktop","mobile"],"requires_reference_comparison":true}],
            "delivery_summary":{"effective_passes":0,"unresolved":[{"id":"scene","status":"insufficient_observation"}]}});
        let before = original.clone();
        let receipt = model_result("record_check", &original, "archive-hash").unwrap();
        assert!(receipt.to_string().len() < original.to_string().len() / 2);
        assert_eq!(original, before);
        assert_eq!(
            receipt["recorded"]["observations"],
            original["recorded"]["observations"]
        );
        assert_eq!(
            receipt["recorded"]["validation"],
            original["recorded"]["validation"]
        );
        assert_eq!(receipt["recorded"]["artifact_changed_since_check"], true);
        assert_eq!(
            receipt["recorded"]["evidence"]["result_sha256"],
            "original-hash"
        );
        assert_eq!(
            receipt["acceptance_status"][0]["source_requirement"],
            original["acceptance_status"][0]["source_requirement"]
        );
        assert_eq!(
            receipt["acceptance_status"][0]["status"],
            "insufficient_observation"
        );
        assert_eq!(
            receipt["delivery_summary"]["unresolved_ids"],
            json!(["scene"])
        );
        assert_eq!(receipt["details"]["original_output_id"], "archive-hash");
        assert_eq!(
            Some(receipt),
            model_result("record_check", &original, "archive-hash")
        );
        assert!(model_result("read_file", &original, "archive-hash").is_none());
        assert!(model_result("record_check",&json!({"ok":false,"error":"missing image_index","draft":{"missing_fields":["image_index"]}}),"archive-hash").is_none());
    }

    #[test]
    fn repair_hint_names_only_inputs_captured_unchanged_at_execution() {
        let call = crate::protocol::Call { id:"probe".into(), name:"shell".into(), arguments:json!({"command":"test"}) };
        let mut assistant = Message::text("assistant", ""); assistant.calls.push(call.clone());
        let history = vec![assistant, Message::result(&call,json!({"ok":true,"exit_code":0,
            "artifact_observation":{"before":{"declared.py":{"sha256":"a"},"changed.py":{"sha256":"b"}},
                "after":{"declared.py":{"sha256":"a"},"changed.py":{"sha256":"c"}}}}).to_string())];
        let hint = repair_hint(&history);
        assert_eq!(hint["recent_observations"][0]["stable_input_paths"], json!(["declared.py"]));
        assert!(!hint.to_string().contains("undeclared.py"));
        assert_eq!(hint["recent_observations"][0]["evidence_call_id"],"probe");
        assert!(hint["recent_observations"][0].get("assessment").is_none());
    }

    #[test]
    fn repair_hint_exposes_actual_image_index_and_measured_selectors() {
        use crate::protocol::{Attachment, Call};
        let call = Call {
            id: "capture".into(),
            name: "browser".into(),
            arguments: json!({"action":"observe"}),
        };
        let mut assistant = Message::text("assistant", "");
        assistant.calls.push(call.clone());
        let mut result=Message::result(&call,json!({"ok":true,"screenshots":[{"path":"artifacts/original.png"}],"frame_observations":[{"scope":"viewport","geometry_changed":true,
            "targets":[{"selector":"#rider","geometric_coverage":"complete","occlusion":"clear_at_samples"}]}]}).to_string());
        result.images.push(Attachment {
            name: "frame.png".into(),
            mime: "image/png".into(),
            base64: "aW1hZ2U=".into(),
        });
        let hint = repair_hint(&[assistant.clone(), result.clone()]);
        assert_eq!(
            hint["recent_observations"][0]["evidence_call_id"],
            "capture"
        );
        assert_eq!(
            hint["recent_observations"][0]["images"][0]["image_index"],
            0
        );
        assert_eq!(
            hint["recent_observations"][0]["images"][0]["geometry_changed"],
            true
        );
        assert_eq!(
            hint["recent_observations"][0]["images"][0]["targets"][0]["selector"],
            "#rider"
        );
        assert_eq!(hint["recent_observations"][0]["saved_paths"],json!(["artifacts/original.png"]));
        let mut history=vec![];
        for index in 0..8 {
            let id=format!("capture-{index}");
            let mut assistant=assistant.clone();assistant.calls[0].id=id.clone();
            let mut result=result.clone();result.call_id=Some(id);
            result.images=vec![result.images[0].clone();4];
            history.extend([assistant,result]);
        }
        let bounded=repair_hint(&history);
        let candidates=bounded["recent_observations"].as_array().unwrap();
        assert_eq!(candidates.len(),8);
        assert_eq!(candidates.iter().map(|c|c["images"].as_array().unwrap().len()).sum::<usize>(),4);
        assert_eq!(candidates[1]["omitted_images"],4);
    }

    /// Offline measurement only; never invokes a model or modifies the log.
    #[test]
    #[ignore = "set TEXO_CHECK_RECEIPT_LOG to a session events.jsonl"]
    fn replay_logged_receipts() {
        let path = std::env::var("TEXO_CHECK_RECEIPT_LOG").expect("TEXO_CHECK_RECEIPT_LOG");
        let mut count = 0;
        let mut before = 0;
        let mut after = 0;
        for line in std::fs::read_to_string(path).unwrap().lines() {
            let event: Value = serde_json::from_str(line).unwrap();
            if event["type"] != "tool_completed" || event["name"] != "record_check" {
                continue;
            }
            let result: Value = if let Some(text) = event["output"].as_str() {
                serde_json::from_str(text).unwrap()
            } else {
                event["output"].clone()
            };
            if result["ok"] != true {
                continue;
            }
            let receipt = model_result("record_check", &result, &"0".repeat(64))
                .unwrap_or_else(|| result.clone());
            assert_eq!(
                receipt["recorded"]["assessment"],
                result["recorded"]["assessment"]
            );
            for (old, new) in result["acceptance_status"]
                .as_array()
                .unwrap()
                .iter()
                .zip(receipt["acceptance_status"].as_array().unwrap())
            {
                assert_eq!(old["id"], new["id"]);
                assert_eq!(old["status"], new["status"]);
            }
            count += 1;
            before += result.to_string().len();
            after += receipt.to_string().len();
        }
        assert!(count > 0);
        println!(
            "{}",
            json!({"receipts":count,"original_utf8_bytes":before,"projected_utf8_bytes":after,
            "reduction_pct":100.0*(before-after) as f64/before as f64,"unit":"UTF-8 bytes, not model tokens or total session savings"})
        );
    }
}
