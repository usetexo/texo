use super::*;
use std::{
    fs,
    os::unix::fs::{PermissionsExt, symlink},
};

fn fixture() -> (tempfile::TempDir, Memory) {
    let temp = tempfile::tempdir().unwrap();
    fs::create_dir_all(temp.path().join("repo/.git")).unwrap();
    fs::create_dir(temp.path().join("home")).unwrap();
    let memory = Memory::new(&temp.path().join("repo"), &temp.path().join("home"), true).unwrap();
    (temp, memory)
}

#[test]
fn notes_survive_restart_and_topic_details_are_only_loaded_on_demand() {
    let (_temp, memory) = fixture();
    assert!(!memory.directory.exists());
    assert_eq!(memory.status().unwrap()["files"], json!([]));
    assert!(!memory.directory.exists()); // reads have no storage side effects
    memory
        .write("feedback.md", "Topic-only secret sentinel", "")
        .unwrap();
    memory
        .write("MEMORY.md", "- [Testing preference](feedback.md)\n", "")
        .unwrap();
    let reopened = Memory::new(&memory.project, &memory.home, true).unwrap();
    let context = reopened.context().unwrap();
    assert!(context[1].text.contains("Testing preference"));
    assert!(!context[1].text.contains("Topic-only secret sentinel"));
    assert!(context[1].context_summary);
    assert_eq!(context[1].role, "user");
    assert_eq!(
        reopened.read("feedback.md").unwrap()["content"],
        "Topic-only secret sentinel"
    );
    assert_eq!(
        fs::metadata(&memory.directory)
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o700
    );
    assert_eq!(
        fs::metadata(memory.directory.join("feedback.md"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o600
    );
}

#[test]
fn repository_subdirs_aliases_and_linked_worktrees_share_but_clones_do_not() {
    let (temp, memory) = fixture();
    let child = memory.project.join("src/deep");
    fs::create_dir_all(&child).unwrap();
    assert_eq!(
        Memory::new(&child, &memory.home, true).unwrap().directory,
        memory.directory
    );
    let alias = temp.path().join("alias");
    symlink(&child, &alias).unwrap();
    assert_eq!(
        Memory::new(&alias, &memory.home, true).unwrap().directory,
        memory.directory
    );
    let git = memory.project.join(".git/worktrees/test");
    fs::create_dir_all(&git).unwrap();
    fs::write(git.join("commondir"), "../..\n").unwrap();
    let checkout = temp.path().join("checkout");
    fs::create_dir(&checkout).unwrap();
    fs::write(
        checkout.join(".git"),
        format!("gitdir: {}\n", git.display()),
    )
    .unwrap();
    assert_eq!(
        Memory::new(&checkout, &memory.home, true)
            .unwrap()
            .directory,
        memory.directory
    );
    let clone = temp.path().join("clone");
    fs::create_dir_all(clone.join(".git")).unwrap();
    assert_ne!(
        Memory::new(&clone, &memory.home, true).unwrap().directory,
        memory.directory
    );
    let plain = temp.path().join("plain");
    fs::create_dir_all(plain.join("child")).unwrap();
    assert_ne!(
        Memory::new(&plain, &memory.home, true).unwrap().directory,
        Memory::new(&plain.join("child"), &memory.home, true)
            .unwrap()
            .directory
    );
}

#[test]
fn stale_writers_and_deleters_cannot_overwrite_concurrent_changes() {
    let (_temp, memory) = fixture();
    let first = memory.write("note.md", "first", "").unwrap();
    let old = first["sha256"].as_str().unwrap();
    memory.write("note.md", "second", old).unwrap();
    assert!(memory.write("note.md", "lost update", old).is_err());
    assert!(memory.write("note.md", "create overwrite", "").is_err());
    assert!(memory.delete("note.md", old).is_err());
    assert_eq!(memory.read("note.md").unwrap()["content"], "second");
    let dir = memory.directory_fd(false).unwrap().unwrap();
    let _held = lock(&dir).unwrap();
    assert!(memory.write("another.md", "concurrent", "").is_err());
    assert!(!memory.directory.join("another.md").exists());
}

#[test]
fn forgetting_removes_only_the_relevant_index_lines() {
    let (_temp, memory) = fixture();
    memory.write("note.md", "private fact", "").unwrap();
    memory
        .write(
            "MEMORY.md",
            "# Index\n- [Forgotten fact](note.md)\n- [Alias](./note.md)\n- [Keep](other.md)\n",
            "",
        )
        .unwrap();
    let result = command(&memory, "forget note.md").unwrap();
    assert_eq!(result["index_updated"], true);
    assert_eq!(memory.read("note.md").unwrap()["exists"], false);
    assert_eq!(
        memory.read("MEMORY.md").unwrap()["content"],
        "# Index\n- [Keep](other.md)\n"
    );
}

#[test]
fn opt_out_persists_without_erasing_and_cannot_override_config() {
    let (_temp, memory) = fixture();
    memory.write("MEMORY.md", "Remembered", "").unwrap();
    memory.set_enabled(false).unwrap();
    let reopened = Memory::new(&memory.project, &memory.home, true).unwrap();
    assert!(!reopened.enabled().unwrap());
    assert!(reopened.context().unwrap().is_empty());
    assert!(
        reopened
            .execute("memory_read", &json!({"path":"MEMORY.md"}))
            .is_err()
    );
    assert_eq!(reopened.read("MEMORY.md").unwrap()["content"], "Remembered"); // user inspection still works
    reopened.set_enabled(true).unwrap();
    assert!(reopened.context().unwrap()[1].text.contains("Remembered"));
    let configured_off = Memory::new(&memory.project, &memory.home, false).unwrap();
    assert!(!configured_off.enabled().unwrap());
    assert!(configured_off.set_enabled(true).is_err());
}

#[test]
fn oversized_index_is_written_with_error_and_load_remains_bounded() {
    let (_temp, memory) = fixture();
    let oversized=memory.write("MEMORY.md", &"line\n".repeat(201), "").unwrap();
    assert_eq!(oversized["ok"],false); assert_eq!(oversized["written"],true);
    assert_eq!(memory.read("MEMORY.md").unwrap()["sha256"],oversized["sha256"]);
    let oversized=memory.write("MEMORY.md", &"a".repeat(INDEX_BYTES + 1), oversized["sha256"].as_str().unwrap()).unwrap();
    assert_eq!(oversized["ok"],false);
    assert!(
        memory
            .write("note.md", &"a".repeat(FILE_BYTES + 1), "")
            .is_err()
    );
    memory.write("MEMORY.md", "valid", oversized["sha256"].as_str().unwrap()).unwrap();
    fs::write(
        memory.directory.join("MEMORY.md"),
        format!("{}TAIL_SENTINEL", "好".repeat(30_000)),
    )
    .unwrap();
    let notes = &memory.context().unwrap()[1].text;
    assert!(notes.contains("Index truncated"));
    assert!(!notes.contains("TAIL_SENTINEL"));
    assert!(notes.len() < INDEX_BYTES + 400);
    fs::write(
        memory.directory.join("MEMORY.md"),
        format!("{}TAIL_SENTINEL", "line\n".repeat(200)),
    )
    .unwrap();
    assert!(!memory.context().unwrap()[1].text.contains("TAIL_SENTINEL"));
}

#[test]
fn topic_timestamp_is_runtime_owned_and_hash_matches_stamped_content() {
    let (_temp,memory)=fixture();
    let content="---\nname: testing\nmodified: old\ntype: feedback\n---\nKeep this body.\n";
    let written=memory.write("testing.md",content,"").unwrap();
    let read=memory.read("testing.md").unwrap();
    let saved=read["content"].as_str().unwrap();
    assert!(saved.ends_with("---\nKeep this body.\n"));
    assert!(!saved.contains("modified: old"));
    assert_eq!(saved.matches("modified:").count(),1);
    let date=saved.lines().find(|line|line.starts_with("modified:")).unwrap();
    assert!(date.contains('T') && date.contains('Z'));
    assert_eq!(written["sha256"],read["sha256"]);
    assert!(memory.write("testing.md",content,"").is_err());
}

#[test]
fn rejects_path_escape_symlinks_hardlinks_and_special_files() {
    let (temp, memory) = fixture();
    let outside = temp.path().join("outside.md");
    fs::write(&outside, "untouched").unwrap();
    for path in [
        "../outside.md",
        "/tmp/outside.md",
        "nested/topic.md",
        ".disabled",
        "script.sh",
    ] {
        assert!(memory.write(path, "bad", "").is_err());
        assert!(memory.read(path).is_err());
    }
    memory.write("good.md", "safe", "").unwrap();
    symlink(&outside, memory.directory.join("link.md")).unwrap();
    fs::hard_link(&outside, memory.directory.join("hard.md")).unwrap();
    for name in ["link.md", "hard.md"] {
        assert!(memory.read(name).is_err());
        assert!(memory.write(name, "bad", &hash(b"untouched")).is_err());
        assert!(memory.delete(name, &hash(b"untouched")).is_err());
    }
    let fifo = CString::new(
        memory
            .directory
            .join("pipe.md")
            .as_os_str()
            .as_encoded_bytes(),
    )
    .unwrap();
    assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
    assert!(memory.read("pipe.md").is_err());
    assert_eq!(fs::read_to_string(outside).unwrap(), "untouched");
    let moved = memory.directory.with_file_name("saved");
    fs::rename(&memory.directory, &moved).unwrap();
    symlink(&moved, &memory.directory).unwrap();
    assert!(memory.read("good.md").is_err());
    assert!(memory.write("new.md", "bad", "").is_err());
}

#[test]
fn known_credentials_are_redacted_before_notes_are_written() {
    let (_temp, memory) = fixture();
    let config = Config {
        api_key: Some("memory-test-secret-123".into()),
        ..Default::default()
    };
    let session = memory.home.join("session");
    let trace = crate::trace::Trace::open_internal(&session, &config).unwrap();
    let runtime = tokio::runtime::Runtime::new().unwrap();
    runtime.block_on(crate::trace::CURRENT.scope(trace, async {
        let result = memory.execute("memory_write", &json!({"path":"note.md","content":"key memory-test-secret-123","expected_sha256":""})).unwrap();
        let saved = memory.read("note.md").unwrap();
        assert_eq!(saved["content"], "key [REDACTED]");
        assert_eq!(result["sha256"], saved["sha256"]);
    }));
}
