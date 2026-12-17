//! Bounded reminders about observable activity, never an assertion that a task is stalled.
use crate::protocol::Call;
use serde_json::{Value, json};
use std::{collections::{HashSet, VecDeque}, time::{Duration, Instant}};

#[derive(Default)]
pub struct Tracker {
    last_visible: Option<Instant>,
    last_visibility_reminder: Option<Instant>,
    reads: usize,
    edits: usize,
    last_reminder: usize,
    recent: VecDeque<Observation>,
    commands: usize,
    revision: usize,
    observations: HashSet<String>,
    coverage_updates: usize,
    recorded_coverage: HashSet<String>,
    inspection_batches: usize,
    recent_generations: VecDeque<Value>,
    large_generation: bool,
    edit_trace: VecDeque<(String, String, String)>,
    edit_reversals: usize,
    criterion_attempts: std::collections::BTreeMap<String, usize>,
}

/// Classifies observable calls, never the intent or correctness of hidden reasoning.
pub fn generation_profile(message: &crate::protocol::Message, usage: Option<&Value>, elapsed_ms: u64) -> Value {
    let mut counts = std::collections::BTreeMap::<&str, usize>::new();
    let mut activities = std::collections::BTreeSet::new();
    for call in &message.calls {
        *counts.entry(&call.name).or_default() += 1;
        activities.insert(if crate::tools::is_edit(&call.name) { "file_edit" }
            else if matches!(call.arguments["purpose"].as_str(), Some("verification" | "independent_check")) { "declared_verification" }
            else if crate::tools::is_read(&call.name)
                || matches!(call.name.as_str(), "read_user_request" | "read_tool_output" | "web_search" | "web_fetch" | "load_skill" | "read_skill_resource")
                || call.arguments["purpose"] == "inspection" { "inspection" }
            else { "other_tool" });
    }
    let activity = if activities.is_empty() { "text" } else if activities.len() == 1 {
        activities.first().copied().unwrap()
    } else { "mixed" };
    json!({"activity":activity,"elapsed_ms":elapsed_ms,"tool_counts":counts,
        "output_tokens":usage.and_then(|u|u["output_tokens"].as_u64()),
        "visible_text_chars":message.text.trim().chars().count(),
        "reasoning_chars":message.reasoning_content.as_ref().map_or(0,|s|s.chars().count()),
        "tool_argument_bytes":message.calls.iter().map(|c|c.arguments.to_string().len()).sum::<usize>(),
        "classification":"observable calls and caller-declared purposes; not an inferred phase or quality verdict"})
}

struct Observation {
    fingerprint: String,
    evidence: Value,
    repeat_candidate: bool,
}

pub struct Reminder {
    pub message: String,
    pub evidence: Value,
}

impl Reminder {
    pub fn with_verification(mut self, focus: Value) -> Self {
        // Full source excerpts and assessments stay in the diagnostic event and ledger.
        // Repeating them in every reminder both bloats context and promotes stale notes.
        let ids = |key: &str| -> Vec<String> {
            focus[key].as_array().into_iter().flatten().take(4)
                .filter_map(|c|c["id"].as_str()).map(|id|id.chars().take(80).collect()).collect()
        };
        let brief = json!({"pending_criteria":ids("pending_criteria"),
            "discrepancies":ids("discrepancies"),"pending_followups":ids("pending_followups")});
        if brief.as_object().unwrap().values().any(|v|!v.as_array().unwrap().is_empty()) {
            self.message.push_str(&format!(" Recorded focus IDs: {brief}. Consult current requests and linked checks; these model-authored notes are not a complete requirement list or proof of correctness."));
        }
        self.evidence["verification_focus"] = focus;
        self
    }
}

impl Tracker {
    pub fn observe_generation(&mut self, profile: Value) {
        if profile["visible_text_chars"].as_u64().is_some_and(|n|n>0) {
            self.last_visible = Some(Instant::now());
        }
        self.large_generation |= profile["elapsed_ms"].as_u64().is_some_and(|n|n >= 60_000)
            || profile["output_tokens"].as_u64().is_some_and(|n|n >= 8192);
        self.recent_generations.push_back(profile);
        if self.recent_generations.len() > 4 { self.recent_generations.pop_front(); }
    }

    pub fn observe(&mut self, call: &Call, result: &Value) {
        if let Some(id) = call.arguments["criterion_id"].as_str() {
            *self.criterion_attempts.entry(id.to_owned()).or_default() += 1;
        }
        if result["ok"] == true && call.name == "edit_file" {
            let path = call.arguments["path"].as_str().unwrap_or("").to_owned();
            let before = crate::tools::text_hash(call.arguments["old_text"].as_str().unwrap_or(""));
            let after = crate::tools::text_hash(call.arguments["new_text"].as_str().unwrap_or(""));
            if before != after && self.edit_trace.iter().any(|(p,a,b)|p==&path && a==&after && b==&before) {
                self.edit_reversals += 1;
            }
            self.edit_trace.push_back((path,before,after));
            if self.edit_trace.len()>24 { self.edit_trace.pop_front(); }
        }
        if result["ok"] == true && (crate::tools::is_edit(&call.name) || call.name == "apply_refactor") {
            self.revision += 1;
            // A relevant edit may justify rerunning a previously passing check.
            // Shell/external changes are not fully observable; the reminder says so.
            self.recent.clear();
            self.inspection_batches = 0;
        }
        let outcome = json!({"ok":result["ok"],"exit_code":result["exit_code"],
            "error":result["error"],"stdout":result["stdout"],"stderr":result["stderr"],
            "text":result["text"],"matches":result["matches"],"sha256":result["sha256"],"value":result["value"],"url":result["url"],
            "status":observation_status(result)});
        let substantive = result["ok"] == false || result["complete_within_selection"] == false
            || result["error"].as_str().is_some_and(|s| !s.is_empty())
            || result["stdout"].as_str().is_some_and(|s| s.len() >= 20)
            || result["stderr"].as_str().is_some_and(|s| s.len() >= 20)
            || result["text"].as_str().is_some_and(|s| s.len() >= 20)
            || result["matches"].is_array() || !result["value"].is_null();
        // Equal output from distinct requests is not a repeated observation: different
        // checks and browser actions can legitimately report the same result. Purpose
        // is an annotation, so changing it alone must not disguise an identical request.
        let mut args = crate::check_context::probe_arguments(call);
        if let Some(obj) = args.as_object_mut() { obj.remove("purpose"); }
        let scope = if crate::tools::is_read(&call.name) {
            if let Some(path) = args["path"].as_str() {
                let normalized = std::path::Path::new(path).components().collect::<std::path::PathBuf>();
                args["path"] = normalized.to_string_lossy().into_owned().into();
            }
            // Counts/truncation can change even when a search still has no matches.
            json!({"arguments":args,"scope":result["scope"],"searched_files":result["searched_files"],
                "scanned_paths":result["scanned_paths"],"skipped":result["skipped"],
                "truncated":result["truncated"],"truncation_reasons":result["truncation_reasons"],
                "complete_within_scope":result["complete_within_scope"],"outcome":result["outcome"],
                "range":[result["start_line"],result["end_line"],result["range_complete"]]})
        } else { json!({"arguments":args}) };
        let fingerprint = crate::tools::text_hash(&format!("{}:{}:{}:{}", self.revision, call.name, scope, outcome));
        if substantive { self.observations.insert(fingerprint.clone()); }
        if call.name == "record_check" && result["ok"] == true {
            let recorded = &result["recorded"];
            let signature = json!({"id":recorded["id"],"scope":recorded["scope"],"coverage":recorded["coverage"],"version":recorded["artifact_version"],"assessment":recorded["assessment"],"observation":recorded["observed"],"revision":self.revision}).to_string();
            if self.recorded_coverage.insert(signature) { self.coverage_updates += 1; }
        }
        if matches!(call.name.as_str(), "shell" | "browser" | "computer" | "web_search" | "web_fetch") || crate::tools::is_read(&call.name) || result["ok"] == false {
            self.recent.push_back(Observation {
                fingerprint,
                evidence: json!({"call_id":call.id,"tool":call.name,
                    "action":crate::tools::summary(call).chars().take(240).collect::<String>(),
                    "ok":result["ok"],"exit_code":result["exit_code"],
                    "status":observation_status(result),
                    "result_excerpt":outcome.to_string().chars().take(480).collect::<String>()}),
                repeat_candidate: substantive,
            });
            if self.recent.len() > 24 {
                self.recent.pop_front();
            }
            if call.name == "shell" {
                self.commands += 1;
            }
        }
        if result["ok"] != true {
            return;
        }
        if crate::tools::is_edit(&call.name) || call.name == "apply_refactor" {
            self.edits += 1;
        } else if crate::tools::is_read(&call.name)
            || matches!(call.name.as_str(), "web_search" | "web_fetch")
            || (call.name == "shell"
                && call.arguments["command"].as_str().is_some_and(|c| {
                    // This only selects a reminder; it grants no permission and never
                    // treats an arbitrary shell invocation as successful validation.
                    ["sed ", "grep ", "rg ", "cat ", "head ", "tail "]
                        .iter()
                        .any(|prefix| c.starts_with(prefix) || c.contains(&format!("&& {prefix}")))
                }))
        {
            self.reads += 1;
        }
    }

    pub fn reminder(&mut self, round: usize) -> Option<Reminder> {
        self.reminder_at(round, Instant::now())
    }

    fn reminder_at(&mut self, round: usize, now: Instant) -> Option<Reminder> {
        let visible = *self.last_visible.get_or_insert(now);
        let last_notice = self.last_visibility_reminder.unwrap_or(visible).max(visible);
        let visibility_due = now.saturating_duration_since(last_notice) >= Duration::from_secs(60);
        let visibility_message = "Give a brief visible update in the user's language: confirmed finding, remaining material uncertainty, and the next useful action. Tool activity and hidden reasoning do not replace progress text.";

        let repeat = self
            .recent
            .back()
            .filter(|last| last.repeat_candidate)
            .map(|last| {
                self.recent
                    .iter()
                    .filter(|o| o.repeat_candidate && o.fingerprint == last.fingerprint)
                    .count()
            })
            .unwrap_or(0);
        let elapsed = round.saturating_sub(self.last_reminder);
        let repeated = (repeat >= 3 || self.edit_reversals > 0) && elapsed >= 3;
        let costly = self.large_generation && (elapsed >= 3 || self.last_reminder == 0 && round > 0);
        if costly && !repeated {
            self.last_reminder = round;
            self.large_generation = false;
            let mut message = "Generation cost checkpoint: a recent generation took at least 60 seconds or emitted at least 8192 output tokens. These are observation thresholds, not budgets, proof of waste or stop conditions. Prefer the next concrete, independently inspectable change or discriminating check over reconstructing the entire design. Preserve requested scope and validation, keep configured model/effort.".to_owned();
            if visibility_due {
                self.last_visibility_reminder = Some(now);
                message.push(' ');
                message.push_str(visibility_message);
            }
            return Some(Reminder {
                message,
                evidence: json!({"reason":"generation_cost","large_generation_observed":true,
                    "recent_generations":self.recent_generations}),
            });
        }
        if !repeated && !costly && (elapsed < 12 || (self.reads < 12 && self.edits < 8 && self.commands < 8)) {
            return visibility_due.then(|| {
                self.last_visibility_reminder = Some(now);
                Reminder { message:visibility_message.into(), evidence:json!({"reason":"visible_progress_due",
                    "silent_ms":now.saturating_duration_since(visible).as_millis()}) }
            });
        }
        if self.reads >= 8 && self.edits == 0 {
            self.inspection_batches += 1;
        } else {
            self.inspection_batches = 0;
        }
        let evidence = json!({"inspection_checkpoints":self.inspection_batches,"reads":self.reads,"edits":self.edits,"commands":self.commands,
            "recent_generations":self.recent_generations,"large_generation_observed":costly,
            "new_observations":self.observations.len(),"coverage_updates":self.coverage_updates,
            "observed_workspace_revision":self.revision,
            "identical_recent_outcomes":repeat,"edit_reversals":self.edit_reversals,"criterion_attempts":self.criterion_attempts,
            "recent_outcomes":self.recent.iter().rev().take(4).map(|o|o.evidence.clone()).collect::<Vec<_>>()});
        self.last_reminder = round;
        self.large_generation = false;
        self.edit_reversals = 0;
        self.reads = 0;
        self.edits = 0;
        self.commands = 0;
        self.observations.clear(); self.coverage_updates = 0;
        let trigger = if repeated {
            "Repeated scoped reads, reported command outcomes or an edit reversal were observed. Use a fixed input/state trace and check for a relevant change before repeating. This is not a task stop condition. "
        } else {
            "A batch of tool activity has completed. "
        };
        let mut message = format!("Progress checkpoint: {trigger}Before the next tool call, identify an unresolved question that could materially change the requested answer or result. Inspect the most direct evidence for it; avoid peripheral expansion. If the requested outcome is supported, deliver it with the actual conditions and uncertainty. For implementation, continue necessary changes and validation. For advice, explanation or read-only investigation, no file edit is expected; absent edits do not establish a stall. Preserve the user's scope and quality target. Counts are observations, not budgets, stop conditions or proof of completion.");
        let limits: Vec<_> = self.recent.iter().rev().take(4)
            .filter(|o| !o.evidence["status"].as_object().is_none_or(|s|s.is_empty()))
            .map(|o|json!({"call_id":o.evidence["call_id"],"tool":o.evidence["tool"],"status":o.evidence["status"]}))
            .collect();
        if !limits.is_empty() {
            message.push_str(&format!(" Recent tool conditions: {}. These describe execution or delivered evidence, not correctness. Recover only conditions material to the requested result; preserve uncertainty when reporting partial coverage.",serde_json::to_string(&limits).unwrap()));
        }
        if self.inspection_batches >= 2 {
            message.push_str(" For a genuinely unresolved discrepancy, retain observations and counterevidence in save_handoff; a fresh-context read-only delegate review is optional when useful and authorized, never required by counts.");
        }
        if visibility_due {
            self.last_visibility_reminder = Some(now);
            message.push(' ');
            message.push_str(visibility_message);
        }
        Some(Reminder { message, evidence })
    }
}

/// Keep explicit failure and coverage facts even when no prose was returned.
/// Do not classify an arbitrary exit code or infer an unobserved network cause.
fn observation_status(result: &Value) -> Value {
    let mut status = serde_json::Map::new();
    for key in ["error_code", "retryable", "timed_out", "partial", "execution_state",
        "read_status", "complete_within_scope", "complete_within_selection", "truncated", "outcome"] {
        if let Some(value) = result.get(key) {
            let value = match value {
                Value::Bool(_) => value.clone(),
                Value::String(text) => Value::String(text.chars().take(160).collect()),
                _ => continue,
            };
            status.insert(key.into(), value);
        }
    }
    Value::Object(status)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn empty_failures_retain_recovery_conditions_without_marking_running_as_failure() {
        let call = Call { id:"probe".into(),name:"shell".into(),arguments:json!({"command":"inspect","timeout_seconds":5}) };
        let mut tracker = Tracker::default();
        for _ in 0..3 {
            tracker.observe(&call,&json!({"ok":false,"timed_out":true,"retryable":false,"execution_state":"completed","stdout":"","stderr":""}));
        }
        let reminder = tracker.reminder(3).unwrap();
        assert_eq!(reminder.evidence["identical_recent_outcomes"],3);
        assert_eq!(reminder.evidence["recent_outcomes"][0]["status"]["timed_out"],true);
        assert!(reminder.message.contains("\"retryable\":false"));
        let mut tracker = Tracker::default();
        for _ in 0..3 { tracker.observe(&call,&json!({"ok":true,"execution_state":"running"})); }
        assert!(tracker.reminder(3).is_none());
        assert!(tracker.observations.is_empty());
    }

    #[test]
    fn evidence_coverage_changes_are_distinct_and_status_text_is_bounded() {
        let call = Call { id:"page".into(),name:"web_fetch".into(),arguments:json!({"url":"https://example.com"}) };
        let mut tracker = Tracker::default();
        for status in ["partial_text","complete_extracted_text","empty_text"] {
            tracker.observe(&call,&json!({"ok":true,"text":"same delivered text for this observation","read_status":status}));
        }
        assert_eq!(tracker.observations.len(),3);
        assert!(tracker.reminder(3).is_none());
        let status = observation_status(&json!({"error_code":"界".repeat(1000),"retryable":false,"partial":{"untrusted":"object"}}));
        assert_eq!(status["error_code"].as_str().unwrap().chars().count(),160);
        assert_eq!(status["retryable"],false);
        assert!(status.get("partial").is_none());
    }
    #[test]
    fn empty_searches_keep_query_scope_and_actual_coverage() {
        let mut tracker=Tracker::default();
        for (path,query) in [("docs","name"),("sdk","name"),("sdk","endpoint")] {
            tracker.observe(&Call{id:"search".into(),name:"search_text".into(),arguments:json!({"path":path,"query":query})},
                &json!({"ok":true,"matches":[],"searched_files":10,"truncated":false}));
        }
        assert_eq!(tracker.observations.len(),3);
        assert!(tracker.reminder(3).is_none());
        let search=Call{id:"search".into(),name:"search_text".into(),arguments:json!({"path":"sdk","query":"endpoint"})};
        // An incomplete scan and a complete empty scan cannot be collapsed.
        tracker.observe(&search,&json!({"ok":true,"matches":[],"searched_files":3,"truncated":true}));
        assert_eq!(tracker.observations.len(),4);
        for _ in 0..3 {
            tracker.observe(&search,&json!({"ok":true,"matches":[],"searched_files":10,"truncated":false}));
        }
        assert_eq!(tracker.reminder(7).unwrap().evidence["identical_recent_outcomes"],4);
    }
    #[test]
    fn same_text_in_different_files_or_ranges_is_not_a_repeated_read() {
        let mut tracker=Tracker::default();
        for (path,start) in [("a",1),("b",1),("./a",2)] {
            tracker.observe(&Call{id:"read".into(),name:"read_file".into(),arguments:json!({"path":path,"start_line":start})},
                &json!({"ok":true,"text":"same sufficiently long text"}));
        }
        assert_eq!(tracker.observations.len(),3);
        assert!(tracker.reminder(3).is_none());
    }
    #[test]
    fn visible_progress_reminder_uses_cumulative_silence_and_does_not_add_a_gate() {
        let mut tracker=Tracker::default();let start=Instant::now();
        assert!(tracker.reminder_at(0,start).is_none());
        // Many short generations still leave the user waiting.
        for round in 1..=6 {
            tracker.observe_generation(json!({"visible_text_chars":0,"elapsed_ms":10000}));
            let reminder=tracker.reminder_at(round,start+Duration::from_secs(round as u64*10));
            assert_eq!(reminder.is_some(),round==6);
            if let Some(reminder)=reminder { assert_eq!(reminder.evidence["reason"],"visible_progress_due"); }
        }
        assert!(tracker.reminder_at(7,start+Duration::from_secs(61)).is_none());
        tracker.last_visible=Some(start+Duration::from_secs(80));
        assert!(tracker.reminder_at(8,start+Duration::from_secs(130)).is_none());
        assert!(tracker.reminder_at(9,start+Duration::from_secs(140)).is_some());
    }
    #[test]
    fn reminder_text_is_bounded_while_diagnostic_evidence_keeps_details() {
        let mut tracker=Tracker::default();
        for i in 0..12 {
            tracker.observe(&Call{id:i.to_string(),name:"read_file".into(),arguments:json!({"path":i.to_string()})},
                &json!({"ok":true,"text":"x".repeat(10000)}));
        }
        let reminder=tracker.reminder(12).unwrap().with_verification(json!({
            "user_request_excerpts":[{"text":"a".repeat(10000)}],
            "pending_criteria":[{"id":"a","criterion":"b".repeat(10000)}]}));
        assert!(reminder.message.len()<1800);
        assert!(reminder.evidence.to_string().len()>20000);
        assert!(!reminder.message.contains("aaaaaaaaaa"));
    }
    #[test]
    fn costly_generations_create_bounded_checkpoints_without_changing_execution_policy() {
        let mut tracker = Tracker::default();
        let mut message = crate::protocol::Message::text("assistant", "One concrete change follows");
        message.calls.push(Call { id:"edit".into(), name:"write_file".into(), arguments:json!({"path":"one.rs","content":"code"}) });
        let profile = generation_profile(&message, Some(&json!({"output_tokens":9000})), 100);
        assert_eq!(profile["activity"], "file_edit");
        tracker.observe_generation(profile);
        let checkpoint = tracker.reminder(1).unwrap();
        assert_eq!(checkpoint.evidence["large_generation_observed"], true);
        assert!(checkpoint.message.contains("not budgets"));
        assert!(tracker.reminder(2).is_none());
        for _ in 0..8 { tracker.observe_generation(generation_profile(&message, None, 10)); }
        assert_eq!(tracker.recent_generations.len(), 4);
        assert_eq!(tracker.recent_generations[0]["output_tokens"], Value::Null);
    }
    #[test]
    fn varied_inspection_batches_suggest_review_without_claiming_a_stall() {
        let mut tracker = Tracker::default();
        for batch in 0..2 {
            for i in 0..12 {
                tracker.observe(&Call { id:format!("{batch}-{i}"), name:"read_file".into(), arguments:json!({"path":format!("file-{i}")}) },
                    &json!({"ok":true,"text":format!("A different observation from batch {batch} file {i}")}));
            }
            let reminder=tracker.reminder((batch+1)*12).unwrap();
            assert_eq!(reminder.evidence["inspection_checkpoints"],batch+1);
            if batch==1 {
                assert!(reminder.message.contains("fresh-context read-only delegate review"));
                assert!(reminder.message.contains("do not establish a stall"));
            }
        }
        tracker.observe(&Call{id:"edit".into(),name:"edit_file".into(),arguments:json!({})},&json!({"ok":true}));
        assert_eq!(tracker.inspection_batches,0);
    }
    #[test]
    fn a_file_change_allows_a_retest_and_same_reads_do_not_add_evidence() {
        let mut tracker=Tracker::default();
        let command=Call{id:"test".into(),name:"shell".into(),arguments:json!({"command":"node smoke.js"})};
        let result=json!({"ok":true,"exit_code":0,"stdout":"ALL PASS state counter changed"});
        for _ in 0..3 {tracker.observe(&command,&result);}
        let reminder=tracker.reminder(3).unwrap();
        assert_eq!(reminder.evidence["new_observations"],1);
        tracker.observe(&Call{id:"edit".into(),name:"edit_file".into(),arguments:json!({})},&json!({"ok":true}));
        tracker.observe(&command,&result);
        assert!(tracker.reminder(6).is_none());
    }

    #[test]
    fn different_commands_with_equal_results_are_distinct_observations() {
        let mut tracker = Tracker::default();
        for i in 0..3 {
            tracker.observe(&Call { id: i.to_string(), name:"shell".into(), arguments:json!({"command":format!("node bot.js --attempt={i}")}) },
                &json!({"ok":true,"exit_code":0,"stdout":"maxX=596; controller never reached the pipe"}));
        }
        assert_eq!(tracker.observations.len(), 3);
        assert!(tracker.reminder(3).is_none());
    }

    #[test]
    fn repeated_identical_requests_still_trigger_a_focused_checkpoint() {
        let mut tracker = Tracker::default();
        for (purpose, yield_ms) in [("inspection", 0), ("independent_check", 1000), ("verification", 30000)] {
            tracker.observe(&Call { id:purpose.into(), name:"shell".into(),
                arguments:json!({"command":"node bot.js --attempt=1","purpose":purpose,"yield_time_ms":yield_ms}) },
                &json!({"ok":true,"exit_code":0,"stdout":"maxX=596; controller never reached the pipe"}));
        }
        let reminder = tracker.reminder(3).unwrap();
        assert_eq!(reminder.evidence["identical_recent_outcomes"], 3);
        assert_eq!(reminder.evidence["new_observations"], 1);
        assert!(reminder.message.contains("fixed input/state trace"));
        assert!(tracker.reminder(4).is_none());
    }

    #[test]
    fn distinct_browser_and_computer_requests_do_not_collapse_on_equal_values() {
        for tool in ["browser", "computer"] {
            let mut tracker = Tracker::default();
            for target in ["first", "second", "third"] {
                tracker.observe(&Call { id:target.into(), name:tool.into(),
                    arguments:json!({"action":"observe","target":target}) },
                    &json!({"ok":true,"value":{"visible":true}}));
            }
            assert_eq!(tracker.observations.len(), 3);
            assert!(tracker.reminder(3).is_none());
        }
    }

    #[test]
    fn reminders_are_bounded_and_failed_reads_do_not_count() {
        let call = Call {
            id: "r".into(),
            name: "read_file".into(),
            arguments: json!({"path":"ref.asm"}),
        };
        let mut tracker = Tracker::default();
        for index in 0..20 {
            let mut missing = call.clone();
            missing.arguments["path"] = format!("missing-{index}").into();
            tracker.observe(&missing, &json!({"ok":false}));
        }
        assert_eq!(tracker.reads, 0);
        assert!(tracker.reminder(20).is_none());
        for _ in 0..12 {
            tracker.observe(&call, &json!({"ok":true}));
        }
        assert!(tracker.reminder(20).is_some());
        assert!(tracker.reminder(21).is_none());
        for _ in 0..12 {
            tracker.observe(&call, &json!({"ok":true}));
        }
        assert!(tracker.reminder(31).is_none());
        assert!(tracker.reminder(32).is_some());
    }
}

#[cfg(test)]
mod convergence_tests {
    use super::*;
    #[test]
    fn edit_reversals_remain_visible_across_revisions_and_browser_checks() {
        let mut tracker=Tracker::default();
        for (old,new) in [("thin","bold"),("bold","thin")] {
            tracker.observe(&Call{id:"edit".into(),name:"edit_file".into(),arguments:json!({"path":"layout","old_text":old,"new_text":new})},&json!({"ok":true}));
            tracker.observe(&Call{id:"observe".into(),name:"browser".into(),arguments:json!({"action":"observe","criterion_id":"legibility"})},&json!({"ok":true,"value":{"legible":false}}));
        }
        let reminder=tracker.reminder(4).unwrap();assert_eq!(reminder.evidence["edit_reversals"],1);assert_eq!(reminder.evidence["criterion_attempts"]["legibility"],2);
        assert!(reminder.message.contains("not a task stop condition"));
    }
}
