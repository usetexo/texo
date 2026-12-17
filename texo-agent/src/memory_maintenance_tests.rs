use super::*;
use std::fs;

fn provider() -> Provider {
    Provider::new(
        "fixture".into(),
        "http://localhost/v1".into(),
        "fixture".into(),
    )
    .unwrap()
}

fn fixture() -> (tempfile::TempDir, Memory) {
    let temp = tempfile::tempdir().unwrap();
    fs::create_dir_all(temp.path().join("repo/.git")).unwrap();
    fs::create_dir(temp.path().join("home")).unwrap();
    let memory = Memory::new(&temp.path().join("repo"), &temp.path().join("home"), true).unwrap();
    memory
        .write(
            "feedback.md",
            "Use concise Chinese for status updates. Detailed explanations when requested.",
            "",
        )
        .unwrap();
    memory
        .write("MEMORY.md", "- [Communication](feedback.md)", "")
        .unwrap();
    (temp, memory)
}
fn proposal() -> Proposal {
    serde_json::from_value(json!({"entries":[{"summary":"状态简洁中文，明确要求时详细解释","status":"active","sources":[
        {"path":"feedback.md","quote":"Use concise Chinese for status updates. Detailed explanations when requested."},
        {"path":"MEMORY.md","quote":"[Communication](feedback.md)"}]}]})).unwrap()
}
fn publish(memory: &Memory) {
    let work = Work::begin(memory, &Settings::default(), true, &provider())
        .unwrap()
        .unwrap();
    work.commit(proposal(), "fixture".into()).unwrap();
    work.finish("completed", None, false).unwrap();
}

#[test]
fn derived_index_is_source_linked_and_raw_notes_are_unchanged() {
    let (_temp, memory) = fixture();
    let before = memory.read("feedback.md").unwrap();
    publish(&memory);
    let index = memory.context().unwrap();
    assert!(index[1].text.contains("状态简洁中文"));
    assert!(index[1].text.contains("[feedback.md](feedback.md)"));
    assert_eq!(memory.read("feedback.md").unwrap(), before);
    assert_eq!(memory.organization_status().unwrap()["state"], "current");
    memory.organization_command("off").unwrap();
    assert!(memory.context().unwrap()[1].text.contains("Communication"));
    assert!(!memory.context().unwrap()[1].text.contains("状态简洁中文"));
    memory.organization_command("on").unwrap();
    assert!(memory.context().unwrap()[1].text.contains("状态简洁中文"));
}

#[test]
fn edits_additions_and_forgetting_invalidate_organized_context() {
    for change in ["edit", "add", "forget"] {
        let (_temp, memory) = fixture();
        publish(&memory);
        match change {
            "edit" => {
                fs::write(memory.directory.join("feedback.md"), "Changed preference").unwrap()
            }
            "add" => {
                memory.write("new.md", "A new correction", "").unwrap();
            }
            _ => {
                memory
                    .delete(
                        "feedback.md",
                        memory.read("feedback.md").unwrap()["sha256"]
                            .as_str()
                            .unwrap(),
                    )
                    .unwrap();
            }
        }
        assert!(memory.organized_context().unwrap().is_none());
        assert!(!memory.context().unwrap()[1].text.contains("状态简洁中文"));
        assert_eq!(
            memory.organization_status().unwrap()["state"],
            if change == "forget" {
                "missing"
            } else {
                "stale"
            }
        );
        if change == "forget" {
            assert!(!memory.directory.join(CURRENT).exists());
            assert!(!memory.directory.join(PREVIOUS).exists());
        }
    }
}

#[test]
fn stale_candidate_cannot_commit_over_concurrent_edit_or_disable() {
    for disable in [false, true] {
        let (_temp, memory) = fixture();
        let work = Work::begin(&memory, &Settings::default(), true, &provider())
            .unwrap()
            .unwrap();
        if disable {
            memory.set_enabled(false).unwrap();
        } else {
            memory.write("new.md", "Concurrent correction", "").unwrap();
        }
        assert!(work.commit(proposal(), "fixture".into()).is_err());
        assert!(!memory.directory.join(CURRENT).exists());
    }
}

#[test]
fn lease_blocks_duplicate_requests_without_blocking_note_writes() {
    let (_temp, memory) = fixture();
    let work = Work::begin(&memory, &Settings::default(), true, &provider())
        .unwrap()
        .unwrap();
    assert!(
        Work::begin(&memory, &Settings::default(), false, &provider())
            .unwrap()
            .is_none()
    );
    assert!(Work::begin(&memory, &Settings::default(), true, &provider()).is_err());
    memory.write("new.md", "still writable", "").unwrap();
    drop(work);
    assert!(
        Work::begin(&memory, &Settings::default(), true, &provider())
            .unwrap()
            .is_some()
    );
}

#[test]
fn incomplete_fabricated_or_oversized_proposals_are_rejected() {
    let (_temp, memory) = fixture();
    let work = Work::begin(&memory, &Settings::default(), true, &provider())
        .unwrap()
        .unwrap();
    let mut bad = proposal();
    bad.entries[0].sources.pop();
    assert!(work.snapshot.validate(&bad).is_err());
    let mut bad = proposal();
    bad.entries[0].sources[0].quote = "Invented user requirement".into();
    assert!(work.snapshot.validate(&bad).is_err());
    let mut bad = proposal();
    bad.entries[0].summary = "x".repeat(501);
    assert!(work.snapshot.validate(&bad).is_err());
    let mut bad = proposal();
    bad.entries[0].sources[0].path = "../other.md".into();
    assert!(work.snapshot.validate(&bad).is_err());
}

#[test]
fn unchanged_corpus_is_skipped_and_changed_corpus_waits_for_interval() {
    let (_temp, memory) = fixture();
    publish(&memory);
    let dir = memory.directory_fd(false).unwrap().unwrap();
    save_json(&dir, STATE, &Schedule::default()).unwrap();
    assert!(
        Work::begin(&memory, &Settings::default(), false, &provider())
            .unwrap()
            .is_none()
    );
    memory.write("new.md", "new", "").unwrap();
    save_json(
        &dir,
        STATE,
        &Schedule {
            attempted_at_ms: crate::trace::now_ms() as u64,
            outcome: "completed".into(),
            error: None,
            ..Schedule::default()
        },
    )
    .unwrap();
    assert!(
        Work::begin(&memory, &Settings::default(), false, &provider())
            .unwrap()
            .is_none()
    );
    save_json(&dir, STATE, &Schedule::default()).unwrap();
    assert!(
        Work::begin(&memory, &Settings::default(), false, &provider())
            .unwrap()
            .is_some()
    );
}

#[test]
fn crash_or_corrupt_cache_falls_back_and_unreviewed_bytes_never_load() {
    let (_temp, memory) = fixture();
    fs::write(memory.directory.join(CURRENT), b"{broken").unwrap();
    assert!(memory.context().unwrap()[1].text.contains("Communication"));
    fs::remove_file(memory.directory.join(CURRENT)).unwrap();
    publish(&memory);
    let dir = memory.directory_fd(false).unwrap().unwrap();
    let mut artifact: Artifact = json_at(&dir, CURRENT).unwrap().unwrap();
    artifact.proposal.entries[0].sources[0].quote = "not in source".into();
    save_json(&dir, CURRENT, &artifact).unwrap();
    assert!(memory.context().unwrap()[1].text.contains("Communication"));
}

#[test]
fn symlink_artifacts_are_never_followed_and_backup_is_bounded() {
    use std::os::unix::fs::{PermissionsExt, symlink};
    let (temp, memory) = fixture();
    let external = temp.path().join("external");
    fs::write(&external, "private").unwrap();
    symlink(&external, memory.directory.join(CURRENT)).unwrap();
    assert!(memory.context().unwrap()[1].text.contains("Communication"));
    assert!(Work::begin(&memory, &Settings::default(), true, &provider()).is_err());
    assert_eq!(fs::read_to_string(&external).unwrap(), "private");
    fs::remove_file(memory.directory.join(CURRENT)).unwrap();
    publish(&memory);
    let first = fs::read(memory.directory.join(CURRENT)).unwrap();
    publish(&memory);
    assert_eq!(fs::read(memory.directory.join(PREVIOUS)).unwrap(), first);
    assert_eq!(
        fs::metadata(memory.directory.join(CURRENT))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
}

#[test]
fn session_and_permission_policies_cover_background_and_manual_paths() {
    for mode in [
        Mode::ReadOnly,
        Mode::Plan,
        Mode::Default,
        Mode::Auto,
        Mode::AcceptEdits,
        Mode::FullAccess,
    ] {
        assert!(!Organizer::allowed(mode, Policy::Off, true));
        assert_eq!(
            Organizer::allowed(mode, Policy::Inherit, false),
            matches!(mode, Mode::Auto | Mode::AcceptEdits | Mode::FullAccess)
        );
        assert_eq!(
            Organizer::allowed(mode, Policy::Inherit, true),
            !matches!(mode, Mode::ReadOnly | Mode::Plan)
        );
    }
}

#[test]
fn oversize_corpus_is_not_partially_summarized() {
    let (_temp, memory) = fixture();
    for i in 0..4 {
        memory
            .write(&format!("note{i}.md"), &"x".repeat(FILE_BYTES), "")
            .unwrap();
    }
    assert!(Work::begin(&memory, &Settings::default(), true, &provider()).is_err());
    assert!(!memory.directory.join(CURRENT).exists());
}

#[test]
fn durable_failure_budget_distinguishes_changes_manual_work_and_terminal_states() {
    let settings = Settings::default();
    let now = 10_000_000;
    let mut schedule = Schedule {
        request_digest: "request-a".into(),
        attempted_at_ms: now - 1,
        outcome: "failed".into(),
        attempts: 1,
        retryable: true,
        error: None,
        ..Schedule::default()
    };
    assert!(!schedule.eligible("request-a", &settings, false, now));
    assert!(schedule.eligible("request-b", &settings, false, now));
    assert!(schedule.eligible("request-a", &settings, true, now));
    schedule.attempted_at_ms = 1;
    assert!(schedule.eligible("request-a", &settings, false, now));
    schedule.attempts = AUTOMATIC_ATTEMPTS;
    assert!(!schedule.eligible("request-a", &settings, false, now));
    for outcome in ["running", "cancelled", "completed"] {
        schedule.outcome = outcome.into();
        assert!(!schedule.eligible("request-a", &settings, false, now));
    }
    schedule.outcome = "failed".into();
    schedule.attempts = 1;
    schedule.retryable = false;
    assert!(!schedule.eligible("request-a", &settings, false, now));
    let legacy: Schedule =
        serde_json::from_value(json!({"attempted_at_ms":1,"outcome":"failed","error":"legacy"}))
            .unwrap();
    assert!(legacy.eligible("new-identity", &settings, false, now));
}

#[test]
fn request_identity_tracks_effective_inputs_without_session_identity_or_credentials() {
    let (_temp, memory) = fixture();
    let dir = memory.directory_fd(false).unwrap().unwrap();
    let snapshot = Snapshot::read(&memory, &dir).unwrap();
    let original = provider();
    let digest = request_digest(&original, &snapshot).unwrap();
    let mut other = original.clone();
    other.key = "another-private-key".into();
    other.session_id = "another-session".into();
    assert_eq!(request_digest(&other, &snapshot).unwrap(), digest);
    for change in [
        "model",
        "endpoint",
        "protocol",
        "budget",
        "effort",
        "temperature",
        "capacity",
    ] {
        let mut other = original.clone();
        match change {
            "model" => other.model = "another-model".into(),
            "endpoint" => other.base_url = "http://another-host/v1".into(),
            "protocol" => other.kind = crate::config::ProviderKind::OpenaiResponses,
            "budget" => other.max_output_tokens = Some(64000),
            "effort" => other.thinking_budget = Some(8192),
            "temperature" => other.temperature = Some(0.1),
            _ => {
                other.context_overrides.insert(
                    other.model.clone(),
                    crate::context_budget::Limits {
                        context_window: 128000,
                        max_input_tokens: None,
                        max_output_tokens: Some(64000),
                    },
                );
            }
        }
        assert_ne!(
            request_digest(&other, &snapshot).unwrap(),
            digest,
            "{change}"
        );
    }
    memory.write("new.md", "A new constraint", "").unwrap();
    assert_ne!(
        request_digest(&original, &Snapshot::read(&memory, &dir).unwrap()).unwrap(),
        digest
    );
}

#[test]
fn checkpoint_is_not_authority_and_cannot_survive_changes_corruption_or_forgetting() {
    for change in ["model", "source", "corrupt", "forget"] {
        let (_temp, memory) = fixture();
        publish(&memory);
        let old = fs::read(memory.directory.join(CURRENT)).unwrap();
        let work = Work::begin(&memory, &Settings::default(), true, &provider())
            .unwrap()
            .unwrap();
        work.save_checkpoint(&proposal()).unwrap();
        assert!(work.checkpoint().unwrap().is_some());
        work.finish("cancelled", None, false).unwrap();
        drop(work);
        let mut model = provider();
        match change {
            "model" => model.model = "another-model".into(),
            "source" => {
                memory.write("new.md", "Different rule", "").unwrap();
            }
            "corrupt" => fs::write(memory.directory.join(CHECKPOINT), "{broken").unwrap(),
            _ => {
                memory
                    .delete(
                        "feedback.md",
                        memory.read("feedback.md").unwrap()["sha256"]
                            .as_str()
                            .unwrap(),
                    )
                    .unwrap();
                assert!(!memory.directory.join(CHECKPOINT).exists());
                assert!(
                    Work::begin(&memory, &Settings::default(), true, &model)
                        .unwrap()
                        .is_none()
                );
                continue; // Forgetting the only topic also removes its sole index link.
            }
        }
        let work = Work::begin(&memory, &Settings::default(), true, &model)
            .unwrap()
            .unwrap();
        assert!(work.checkpoint().unwrap().is_none(), "{change}");
        if change != "forget" {
            assert_eq!(fs::read(memory.directory.join(CURRENT)).unwrap(), old);
        }
    }
}

#[test]
fn abandoned_running_work_recovers_once_and_completed_artifact_never_replays() {
    let (_temp, memory) = fixture();
    let work = Work::begin(&memory, &Settings::default(), true, &provider())
        .unwrap()
        .unwrap();
    work.save_checkpoint(&proposal()).unwrap();
    let mut crashed = work.schedule.clone();
    crashed.attempted_at_ms = 1;
    let dir = memory.directory_fd(false).unwrap().unwrap();
    // Dropping runs cleanup in a normal process; restoring the running record
    // represents SIGKILL, where destructors cannot execute.
    drop(work);
    save_json(&dir, STATE, &crashed).unwrap();
    let recovered = Work::begin(&memory, &Settings::default(), false, &provider())
        .unwrap()
        .unwrap();
    assert_eq!(recovered.schedule.attempts, 2);
    assert!(recovered.checkpoint().unwrap().is_some());
    recovered.commit(proposal(), "fixture".into()).unwrap();
    recovered.finish("completed", None, false).unwrap();
    drop(recovered);
    assert!(
        Work::begin(&memory, &Settings::default(), false, &provider())
            .unwrap()
            .is_none()
    );
    assert!(!memory.directory.join(CHECKPOINT).exists());
}

#[test]
fn interrupted_observation_records_unknown_consumption_once() {
    let (sender, mut receiver) = tokio::sync::mpsc::unbounded_channel();
    let observation = Observation::new(&provider(), "review", &sender);
    let id = observation.value["usage_id"].clone();
    drop(observation);
    let receipt = receiver.try_recv().unwrap();
    assert_eq!(receipt["usage_id"], id);
    assert!(receipt["usage"].is_null());
    assert_eq!(receipt["outcome"], "cancelled");
    assert!(receiver.try_recv().is_err());
}

#[test]
fn alternating_model_sessions_cannot_reset_each_others_budget() {
    let (_temp, memory) = fixture();
    let a = provider();
    let mut b = provider();
    b.model = "different-model".into();
    for model in [&a, &b] {
        let work = Work::begin(&memory, &Settings::default(), false, model)
            .unwrap()
            .unwrap();
        work.finish("failed", Some("output limit".into()), false)
            .unwrap();
    }
    for model in [&a, &b, &a] {
        assert!(
            Work::begin(&memory, &Settings::default(), false, model)
                .unwrap()
                .is_none()
        );
    }
    let work = Work::begin(&memory, &Settings::default(), true, &a)
        .unwrap()
        .unwrap();
    assert_eq!(work.schedule.attempts, 1); // Explicit work starts a new authorized budget.
    work.finish("failed", None, true).unwrap();
    drop(work);
    let dir = memory.directory_fd(false).unwrap().unwrap();
    let mut schedule: Schedule = json_at(&dir, STATE).unwrap().unwrap();
    schedule.attempted_at_ms = 1;
    schedule.remember();
    save_json(&dir, STATE, &schedule).unwrap();
    let work = Work::begin(&memory, &Settings::default(), false, &a)
        .unwrap()
        .unwrap();
    assert_eq!(work.schedule.attempts, 2);
    work.finish("failed", None, true).unwrap();
    drop(work);
    assert!(
        Work::begin(&memory, &Settings::default(), false, &b)
            .unwrap()
            .is_none()
    );
    assert!(
        Work::begin(&memory, &Settings::default(), false, &a)
            .unwrap()
            .is_none()
    );
}
