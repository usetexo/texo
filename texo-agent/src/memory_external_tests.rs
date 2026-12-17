use super::*;
use std::{fs, os::unix::fs::symlink};

fn fixture(kind: Kind) -> (tempfile::TempDir, Sources) {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    fs::create_dir_all(root.join("project/.git")).unwrap();
    fs::create_dir(root.join("notes")).unwrap();
    let source = Source {
        id: "test".into(),
        kind,
        project: root.join("project"),
        directory: root.join("notes"),
        source_project: None,
    };
    let sources = Sources::new(
        &root.join("project"),
        &root.join("project"),
        &root,
        &[source],
        false,
    )
    .unwrap();
    (temp, sources)
}

fn seed(sources: &Sources, file: &str, content: &str) {
    let path = sources.bindings[0].directory.join(file);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, content).unwrap();
}

fn ready(sources: &mut Sources) {
    sources.frozen = Some(Arc::new(OnceLock::from(Arc::new(scan(&sources.bindings)))));
}

fn group(scope: &Path, body: &str) -> String {
    format!(
        "# Task Group: release\nscope: deployment\napplies_to: cwd={}; reuse_rule=project\n{body}\n",
        scope.display()
    )
}

#[test]
fn bindings_are_explicit_and_copies_need_an_explicit_alias() {
    let (_temp, sources) = fixture(Kind::Claude);
    let original = &sources.bindings[0].source;
    let project = original.project.parent().unwrap().join("copy");
    fs::create_dir(&project).unwrap();
    let home = original.project.parent().unwrap();
    assert!(
        !Sources::new(
            &project,
            &project,
            home,
            std::slice::from_ref(original),
            false
        )
        .unwrap()
        .configured()
    );
    let mut binding = original.clone();
    binding.project = project.clone();
    binding.source_project = Some(original.project.clone());
    assert_eq!(
        Sources::new(&project, &project, home, &[binding], false)
            .unwrap()
            .bindings[0]
            .scope,
        original.project
    );
    let mut bad = original.clone();
    bad.id = "../escape".into();
    assert!(Sources::new(&original.project, &original.project, home, &[bad], false).is_err());
    assert!(!Sources::default().configured());
}

#[test]
fn context_only_routes_and_keyword_search_retrieves_bounded_originals() {
    let (_temp, mut sources) = fixture(Kind::Claude);
    seed(
        &sources,
        "feedback.md",
        "---\nname: Language\ntype: feedback\n---\n中文偏好: 简洁回答\n",
    );
    seed(&sources, "other.md", "unrelated private text");
    ready(&mut sources);
    let context = sources.context().unwrap();
    assert!(context.context_summary);
    assert!(!context.text.contains("中文偏好"));
    assert!(!context.text.contains("unrelated private text"));
    let result = sources.search("中文偏好").unwrap();
    assert_eq!(result["results"].as_array().unwrap().len(), 1);
    assert_eq!(result["results"][0]["path"], "@test/feedback.md");
    assert!(
        sources.read("@test/feedback.md", 0).unwrap()["content"]
            .as_str()
            .unwrap()
            .contains("简洁回答")
    );
    assert!(sources.read("@test/../other.md", 0).is_err());
    assert!(sources.search("").is_err());
    assert!(sources.search(&"x".repeat(257)).is_err());
}

#[test]
fn changed_and_deleted_files_cannot_reappear_from_a_cached_snapshot() {
    let (_temp, mut sources) = fixture(Kind::Claude);
    seed(&sources, "feedback.md", "language preference: Chinese");
    ready(&mut sources);
    seed(&sources, "feedback.md", "language preference: Japanese");
    assert!(sources.read("@test/feedback.md", 0).is_err());
    assert!(
        sources.search("Chinese").unwrap()["results"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    fs::remove_file(sources.bindings[0].directory.join("feedback.md")).unwrap();
    assert!(sources.read("@test/feedback.md", 0).is_err());
    assert!(
        sources.search("Japanese").unwrap()["results"]
            .as_array()
            .unwrap()
            .is_empty()
    );
}

#[test]
fn background_publication_only_changes_a_later_turn_and_cancel_drops_state() {
    let (_temp, mut sources) = fixture(Kind::Claude);
    seed(&sources, "first.md", "first preference");
    ready(&mut sources);
    seed(&sources, "second.md", "second preference");
    sources.refresh();
    for _ in 0..100 {
        if !sources.state.lock().unwrap().running {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(!sources.state.lock().unwrap().running);
    assert!(
        sources.search("second").unwrap()["results"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    sources.freeze();
    assert_eq!(
        sources.search("second").unwrap()["results"][0]["path"],
        "@test/second.md"
    );
    sources.cancel();
    assert!(sources.state.lock().unwrap().catalog.is_none());
}

#[test]
fn codex_global_and_mixed_scopes_are_excluded_and_rollouts_are_checked() {
    let (_temp, mut sources) = fixture(Kind::Codex);
    let project = sources.bindings[0].scope.clone();
    let good = group(
        &project,
        "preferred fixture workflow\n- rollout_summaries/good.md\n- rollout_summaries/wrong.md",
    );
    let bad = group(
        Path::new("/another/project"),
        "other-project confidential sentinel",
    );
    let legacy = format!(
        "# Task Group: old\nscope: workflow\n- rollout_summaries/old.md (cwd={}, updated_at=2026)\nlegacy preference\n",
        project.display()
    );
    let mixed = format!(
        "# Task Group: mixed\nscope: workflow\n- a (cwd={})\n- b (cwd=/another)\nmixed confidential sentinel\n",
        project.display()
    );
    seed(
        &sources,
        "MEMORY.md",
        &format!("global confidential sentinel\n{good}{bad}{legacy}{mixed}"),
    );
    seed(
        &sources,
        "memory_summary.md",
        "global summary confidential sentinel",
    );
    seed(&sources, "raw_memories.md", "raw confidential sentinel");
    seed(
        &sources,
        "rollout_summaries/good.md",
        &format!("cwd: {}\nfixture deployment evidence", project.display()),
    );
    seed(
        &sources,
        "rollout_summaries/wrong.md",
        "cwd: /another/project\nwrong rollout confidential sentinel",
    );
    ready(&mut sources);
    assert!(
        sources.search("confidential sentinel").unwrap()["results"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    let result = sources.search("fixture").unwrap();
    assert_eq!(result["results"].as_array().unwrap().len(), 2);
    let path = result["results"][0]["path"].as_str().unwrap();
    assert!(
        !sources.read(path, 0).unwrap()["content"]
            .as_str()
            .unwrap()
            .contains("confidential")
    );
    assert_eq!(
        sources.search("legacy preference").unwrap()["results"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert!(sources.read("@test/MEMORY.md", 0).is_err());
    assert!(sources.read("@test/memory_summary.md", 0).is_err());
    assert!(sources.read("@test/rollout_summaries/wrong.md", 0).is_err());
}

#[test]
fn symlinks_hardlinks_and_bad_sources_are_isolated() {
    let (_temp, mut sources) = fixture(Kind::Claude);
    seed(&sources, "good.md", "valid preference");
    let dir = sources.bindings[0].directory.clone();
    fs::write(
        dir.parent().unwrap().join("private.md"),
        "outside confidential",
    )
    .unwrap();
    symlink("../private.md", dir.join("link.md")).unwrap();
    fs::hard_link(
        dir.parent().unwrap().join("private.md"),
        dir.join("hard.md"),
    )
    .unwrap();
    let mut bindings = (*sources.bindings).clone();
    let mut missing = bindings[0].clone();
    missing.source.id = "missing".into();
    missing.directory = dir.join("missing");
    bindings.push(missing);
    sources.bindings = Arc::new(bindings);
    ready(&mut sources);
    assert!(
        sources.search("confidential").unwrap()["results"]
            .as_array()
            .unwrap()
            .is_empty()
    );
    assert_eq!(
        sources.search("valid").unwrap()["results"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    assert_eq!(sources.catalog().diagnostics.len(), 3);
    let alias = dir.parent().unwrap().join("alias");
    symlink(&dir, &alias).unwrap();
    assert!(open_directory(&alias).is_err());
    assert!(read_relative(&open_directory(&dir).unwrap(), "../private.md", 100).is_err());
}

#[test]
fn duplicate_contents_are_not_counted_as_independent_evidence_and_pages_are_utf8() {
    let (_temp, mut sources) = fixture(Kind::Claude);
    let content = "中文偏好".repeat(2000);
    seed(&sources, "one.md", &content);
    seed(&sources, "two.md", &content);
    ready(&mut sources);
    assert_eq!(
        sources.search("中文偏好").unwrap()["results"]
            .as_array()
            .unwrap()
            .len(),
        1
    );
    let mut offset = 0;
    let mut full = String::new();
    loop {
        let page = sources.read("@test/one.md", offset).unwrap();
        full.push_str(page["content"].as_str().unwrap());
        if page["next_offset"].is_null() {
            break;
        }
        offset = page["next_offset"].as_u64().unwrap() as usize;
    }
    assert_eq!(full, content);
    assert!(sources.read("@test/one.md", 1).is_err());
}

#[test]
fn memory_switches_and_read_only_adapter_do_not_mutate_external_files() {
    let (temp, sources) = fixture(Kind::Claude);
    seed(&sources, "feedback.md", "test preference");
    let root = temp.path().canonicalize().unwrap();
    let mut memory = super::super::Memory::new(&root.join("project"), &root, true).unwrap();
    memory.external = sources;
    let before = fs::read(memory.external.bindings[0].directory.join("feedback.md")).unwrap();
    assert!(
        memory
            .execute("memory_search", &json!({"query":"preference"}))
            .is_ok()
    );
    assert!(memory.write("@test/feedback.md", "overwrite", "").is_err());
    assert!(memory.delete("@test/feedback.md", "").is_err());
    assert_eq!(
        fs::read(memory.external.bindings[0].directory.join("feedback.md")).unwrap(),
        before
    );
    memory.set_enabled(false).unwrap();
    assert!(memory.context().unwrap().is_empty());
    assert!(
        memory
            .execute("memory_search", &json!({"query":"preference"}))
            .is_err()
    );
    assert!(memory.read("@test/feedback.md").is_err());
}

fn encoded(root: &Path) -> String {
    root.to_string_lossy()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .collect()
}

fn claude_auto_dir(home: &Path, project: &Path) -> PathBuf {
    home.join(".claude/projects")
        .join(encoded(project))
        .join("memory")
}

#[test]
fn auto_discovers_project_claude_and_scoped_codex_sources() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let project = home.join("workspace");
    fs::create_dir(&project).unwrap();
    let claude = claude_auto_dir(&home, &project);
    fs::create_dir_all(&claude).unwrap();
    fs::write(claude.join("feedback.md"), "中文偏好").unwrap();
    let codex = home.join(".codex/memories");
    fs::create_dir_all(&codex).unwrap();
    fs::write(
        codex.join("MEMORY.md"),
        group(&project, "scoped preference"),
    )
    .unwrap();

    let sources = Sources::new(&project, &project, &home, &[], true).unwrap();
    let ids = sources
        .bindings
        .iter()
        .map(|binding| binding.source.id.as_str())
        .collect::<Vec<_>>();
    assert_eq!(ids, ["claude-auto", "codex-auto"]);
    assert_eq!(sources.bindings[0].directory, claude);
    assert_eq!(sources.bindings[0].scope, project);
}

#[test]
fn auto_discovery_is_opt_out_and_ignores_empty_or_unscoped_sources() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let project = home.join("workspace");
    fs::create_dir(&project).unwrap();
    fs::create_dir_all(claude_auto_dir(&home, &project)).unwrap();
    let codex = home.join(".codex/memories");
    fs::create_dir_all(&codex).unwrap();
    fs::write(
        codex.join("MEMORY.md"),
        group(Path::new("/elsewhere"), "foreign preference"),
    )
    .unwrap();

    let sources = Sources::new(&project, &project, &home, &[], true).unwrap();
    assert!(!sources.configured());
    let disabled = Sources::new(&project, &project, &home, &[], false).unwrap();
    assert!(!disabled.configured());
}

#[test]
fn auto_discovery_defers_to_explicit_binding_for_the_same_directory() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let project = home.join("workspace");
    fs::create_dir(&project).unwrap();
    let claude = claude_auto_dir(&home, &project);
    fs::create_dir_all(&claude).unwrap();
    fs::write(claude.join("feedback.md"), "explicit preference").unwrap();
    let explicit = Source {
        id: "explicit".into(),
        kind: Kind::Claude,
        project: project.clone(),
        directory: claude.clone(),
        source_project: None,
    };

    let sources = Sources::new(&project, &project, &home, &[explicit], true).unwrap();
    assert_eq!(sources.bindings.len(), 1);
    assert_eq!(sources.bindings[0].source.id, "explicit");
    assert_eq!(sources.bindings[0].directory, claude);
}

#[test]
fn auto_discovery_never_exceeds_the_per_project_source_limit() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let project = home.join("workspace");
    fs::create_dir(&project).unwrap();
    fs::create_dir_all(claude_auto_dir(&home, &project)).unwrap();
    fs::write(claude_auto_dir(&home, &project).join("feedback.md"), "auto").unwrap();
    let mut configured = Vec::new();
    for index in 0..MAX_SOURCES {
        let directory = home.join(format!("notes-{index}"));
        fs::create_dir(&directory).unwrap();
        configured.push(Source {
            id: format!("manual-{index}"),
            kind: Kind::Claude,
            project: project.clone(),
            directory,
            source_project: None,
        });
    }

    let sources = Sources::new(&project, &project, &home, &configured, true).unwrap();
    assert_eq!(sources.bindings.len(), MAX_SOURCES);
    assert!(
        sources
            .bindings
            .iter()
            .all(|binding| binding.source.id.starts_with("manual-"))
    );
}

#[test]
fn auto_discovery_tries_both_claude_path_encodings() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let project = home.join("work_space.v1");
    fs::create_dir(&project).unwrap();
    let slash_only = home
        .join(".claude/projects")
        .join(project.to_string_lossy().replace('/', "-"))
        .join("memory");
    fs::create_dir_all(&slash_only).unwrap();
    fs::write(slash_only.join("feedback.md"), "slash encoding").unwrap();

    let sources = Sources::new(&project, &project, &home, &[], true).unwrap();
    assert_eq!(sources.bindings.len(), 1);
    assert_eq!(sources.bindings[0].directory, slash_only);
}
