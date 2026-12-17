
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

fn texo_bin() -> &'static str {
    env!("CARGO_BIN_EXE_texo")
}

fn broker_request(home: &Path, request: Value) -> Value {
    let sock = home.join("run/broker.sock");
    let mut stream = UnixStream::connect(&sock)
        .unwrap_or_else(|e| panic!("connect {} failed: {e}", sock.display()));
    stream.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
    let line = format!("{request}\n");
    stream.write_all(line.as_bytes()).unwrap();
    let mut reader = BufReader::new(stream);
    let mut reply = String::new();
    reader.read_line(&mut reply).unwrap();
    serde_json::from_str(&reply).unwrap_or_else(|e| panic!("invalid json {reply:?}: {e}"))
}

struct CleanupGuard {
    home: std::path::PathBuf,
    session_id: Option<String>,
}

impl Drop for CleanupGuard {
    fn drop(&mut self) {
        let sock = self.home.join("run/broker.sock");
        if let Some(id) = self.session_id.take() {
            if let Ok(mut s) = UnixStream::connect(&sock) {
                let _ = s.set_read_timeout(Some(Duration::from_secs(2)));
                let req = json!({"seq": 98, "req": "close_session", "session": id});
                let _ = writeln!(s, "{req}");
                let mut buf = String::new();
                let _ = BufReader::new(s).read_line(&mut buf);
            }
        }
        if let Ok(mut s) = UnixStream::connect(&sock) {
            let _ = s.set_read_timeout(Some(Duration::from_secs(2)));
            let req = json!({"seq": 99, "req": "shutdown"});
            let _ = writeln!(s, "{req}");
            let mut buf = String::new();
            let _ = BufReader::new(s).read_line(&mut buf);
        }
    }
}

fn wait_for_engine_exit(home: &Path, old_pid: u64) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if let Ok(status) = Command::new("/bin/kill")
            .args(["-0", &old_pid.to_string()])
            .status()
        {
            if !status.success() {
                return;
            }
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    panic!("old engine pid {old_pid} did not exit in time (home={})", home.display());
}

#[test]
fn terminal_agent_starts_after_the_broker_launch_directory_is_removed() {
    let root = tempfile::tempdir_in("/tmp").unwrap();
    let release_dir = root.path().join("release");
    let project = root.path().join("project");
    std::fs::create_dir(&release_dir).unwrap();
    std::fs::create_dir(&project).unwrap();

    // The shell models an existing broker whose temporary release tree is gone.
    let result = Command::new("/bin/sh")
        .current_dir(&release_dir)
        .args(["-c", r#"rmdir "$PWD" && exec "$@""#, "launch-host", texo_bin()])
        .args(["__session-host", "--id", "tui-cwd", "--cwd"])
        .arg(&project)
        .args(["--", "/usr/bin/env", "/bin/sh", "-c", "pwd -P > actual-cwd"])
        .env("TEXO_HOME", root.path())
        .env("SHELL", "/bin/sh")
        .env_remove("TEXO_HOST_ADMISSION")
        .output()
        .unwrap();

    assert!(result.status.success(), "{}", String::from_utf8_lossy(&result.stderr));
    let actual = std::fs::read_to_string(project.join("actual-cwd")).unwrap();
    assert_eq!(Path::new(actual.trim_end()), project.canonicalize().unwrap());
}

#[test]
fn archiving_a_shell_launched_agent_stops_its_whole_session_and_unarchive_stays_stopped() {
    let temp = tempfile::Builder::new().prefix("texo-as-").tempdir_in("/tmp").unwrap();
    let home = temp.path();
    let record = home.join("agent-pids");
    let mut guard = CleanupGuard { home: home.to_path_buf(), session_id: None };
    // env execs the fake Agent; the terminal host must retain a separate hidden
    // shell above it. Both Agent and tool ignore ordinary shutdown signals.
    let script = format!("trap '' HUP TERM; sleep 60 & printf '%s %s %s' \"$$\" \"$PPID\" \"$!\" > {}; wait", texo_proto::sh_quote(&record.to_string_lossy()));
    let created = Command::new(texo_bin())
        .args(["new", "--cwd", home.to_str().unwrap(), "--", "/usr/bin/env", "/bin/sh", "-c", &script])
        .env("TEXO_HOME", home).env("SHELL", "/bin/sh")
        .env_remove("TEXO_SESSION").env_remove("TEXO_WORKSPACE").env_remove("TEXO_FOLDER")
        .output().unwrap();
    assert!(created.status.success(), "{}", String::from_utf8_lossy(&created.stderr));
    let id = String::from_utf8(created.stdout).unwrap().trim().to_owned();
    guard.session_id = Some(id.clone());
    let deadline = Instant::now() + Duration::from_secs(5);
    let pids = loop {
        if let Ok(raw) = std::fs::read_to_string(&record) {
            let pids: Vec<u32> = raw.split_whitespace().map(|s| s.parse().unwrap()).collect();
            if pids.len() == 3 { break pids; }
        }
        assert!(Instant::now() < deadline, "Agent must start automatically");
        std::thread::sleep(Duration::from_millis(10));
    };
    assert_ne!(pids[0], pids[1], "Agent must retain its hidden shell parent");
    let before = broker_request(home, json!({"seq":1,"req":"list_sessions"}));
    let host = before["sessions"].as_array().unwrap().iter().find(|s| s["id"] == id).unwrap()["pid"].as_u64().unwrap() as u32;
    assert!(!pids.contains(&host), "session-host must be distinct from Agent, shell and tool");
    let archived = broker_request(home, json!({"seq":2,"req":"set_session_archived","session":id,"archived":true}));
    assert_ne!(archived["res"], "error", "{archived}");
    for pid in pids.iter().copied().chain([host]) {
        assert!(texo_processes::process_identity(pid).is_none(), "archive left process {pid} alive");
    }
    let restored = broker_request(home, json!({"seq":3,"req":"set_session_archived","session":id,"archived":false}));
    assert_ne!(restored["res"], "error", "{restored}");
    let after = broker_request(home, json!({"seq":4,"req":"list_sessions"}));
    let session = after["sessions"].as_array().unwrap().iter().find(|s| s["id"] == id).unwrap();
    let session: texo_proto::Session = serde_json::from_value(session.clone()).unwrap();
    assert!(!session.archived);
    assert!(matches!(session.liveness, texo_proto::Liveness::Restorable), "unarchive must not launch the Agent: {session:?}");
    assert!(matches!(session.state, texo_proto::SessionState::Exited { .. }));
    for pid in pids { assert!(texo_processes::process_identity(pid).is_none()); }
    assert!(record.exists(), "archive preserves the fixture file");
}

#[test]
fn single_texo_binary_survives_engine_restart_without_dropping_session() {
    // Keep socket path short (< 104 bytes on macOS sun_path).
    let temp = tempfile::Builder::new().prefix("texo-a-").tempdir_in("/tmp").unwrap();
    let home = temp.path();
    let mut guard = CleanupGuard {
        home: home.to_path_buf(),
        session_id: None,
    };

    let run_texo = |args: &[&str]| {
        Command::new(texo_bin())
            .args(args)
            .env_remove("CTX_HOME")
            .env("TEXO_HOME", home)
            .env_remove("TEXO_SESSION")
            .env_remove("TEXO_WORKSPACE")
            .env_remove("TEXO_FOLDER")
            .output()
            .expect("spawn texo")
    };

    // 1. Create a long-running terminal session using ONLY the single `texo` binary.
    let created = run_texo(&["new", "--", "/bin/sh", "-c", "sleep 30"]);
    assert!(
        created.status.success(),
        "texo new failed:\nstdout={}\nstderr={}",
        String::from_utf8_lossy(&created.stdout),
        String::from_utf8_lossy(&created.stderr)
    );
    let session_id = String::from_utf8_lossy(&created.stdout).trim().to_string();
    assert!(!session_id.is_empty(), "expected non-empty session id");
    guard.session_id = Some(session_id.clone());

    // 2. Inspect initial Engine PID and session-host PID via broker socket.
    let hello1 = broker_request(home, json!({"seq": 1, "req": "hello", "version": 1}));
    assert_eq!(hello1["res"], "hello", "unexpected hello1: {hello1}");
    let engine_pid_1 = hello1["pid"].as_u64().expect("engine pid 1");

    let list1 = broker_request(home, json!({"seq": 2, "req": "list_sessions"}));
    let sessions1 = list1["sessions"].as_array().expect("sessions array");
    let s1 = sessions1
        .iter()
        .find(|s| s["id"].as_str() == Some(&session_id))
        .expect("session present before restart");
    assert_eq!(s1["liveness"].as_str(), Some("hosted"), "expected hosted session: {s1}");
    let host_pid_1 = s1["pid"].as_u64().unwrap_or_else(|| panic!("host pid 1 missing in {s1}"));
    assert_ne!(host_pid_1, engine_pid_1, "session-host must be a separate OS process");

    // 3. Shut down the Engine completely. The session-host MUST keep running!
    let _ = broker_request(home, json!({"seq": 3, "req": "shutdown"}));
    wait_for_engine_exit(home, engine_pid_1);

    // 4. Invoke `texo ls` — starts a brand-new Engine that reconciles the surviving session-host.
    let ls = run_texo(&["ls"]);
    assert!(
        ls.status.success(),
        "texo ls after engine restart failed:\nstderr={}",
        String::from_utf8_lossy(&ls.stderr)
    );

    let hello2 = broker_request(home, json!({"seq": 4, "req": "hello", "version": 1}));
    let engine_pid_2 = hello2["pid"].as_u64().expect("engine pid 2");
    assert_ne!(engine_pid_2, engine_pid_1, "expected a brand-new Engine process");

    let list2 = broker_request(home, json!({"seq": 5, "req": "list_sessions"}));
    let sessions2 = list2["sessions"].as_array().expect("sessions array after restart");
    let s2 = sessions2
        .iter()
        .find(|s| s["id"].as_str() == Some(&session_id))
        .expect("session survived engine restart");
    assert_eq!(s2["liveness"].as_str(), Some("hosted"), "session must remain hosted: {s2}");
    assert_eq!(
        s2["pid"].as_u64(),
        Some(host_pid_1),
        "session-host PID must remain identical across Engine restart: {s2}"
    );

    // 4b. Verify M3 Engine-owned Layout, Settings, and Sync IPC on the restarted single `texo` Engine.
    let features = hello2["features"].as_array().expect("features array");
    assert!(features.iter().any(|f| f == "engine_layout"));
    assert!(features.iter().any(|f| f == "engine_settings"));
    assert!(features.iter().any(|f| f == "engine_sync"));

    let saved = broker_request(
        home,
        json!({
            "seq": 50,
            "req": "engine_workspaces_save",
            "workspaces": {
                "currentID": "w1",
                "list": [{
                    "id": "w1",
                    "name": "默认",
                    "members": [],
                    "layout": { "folders": [{ "id": "f1", "name": "M3", "collapsed": false }], "placement": {}, "order": {}, "priority": {} }
                }]
            }
        }),
    );
    assert_eq!(saved["res"], "engine_workspaces", "unexpected saved: {saved}");
    assert_eq!(saved["revision"].as_u64(), Some(1));

    let loaded = broker_request(home, json!({"seq": 51, "req": "engine_workspaces_load"}));
    assert_eq!(loaded["workspaces"]["list"][0]["layout"]["folders"][0]["name"], "M3");

    let patched = broker_request(
        home,
        json!({"seq": 52, "req": "engine_settings_patch", "patch": {"homePage": "https://texo.dev"}}),
    );
    assert_eq!(patched["res"], "engine_settings");
    assert_eq!(patched["value"]["homePage"], "https://texo.dev");

    let sync_status = broker_request(home, json!({"seq": 53, "req": "engine_sync_status"}));
    assert_eq!(sync_status["res"], "engine_sync");
    assert_eq!(sync_status["status"]["phase"], "off");

    // 5. Clean up: close session and shut down the second Engine so zero processes leak.
    let closed = broker_request(home, json!({"seq": 6, "req": "close_session", "session": session_id}));
    assert_eq!(closed["res"], "ok", "close_session failed: {closed}");
    guard.session_id = None;
    let _ = broker_request(home, json!({"seq": 7, "req": "shutdown"}));
    wait_for_engine_exit(home, engine_pid_2);
}

#[test]
fn obsolete_home_does_not_select_a_broker_or_hook_directory() {
    let private = tempfile::tempdir_in("/tmp").unwrap();
    let old = private.path().join("obsolete");
    // Match the binary's compiled edition, including the isolated internal root.
    let root = private.path().join(texo_proto::paths::default_home_name());
    let cleanup = CleanupGuard { home: root.clone(), session_id: None };
    let output = Command::new(texo_bin())
        .args(["ls"])
        .env("HOME", private.path())
        .env("CTX_HOME", &old)
        .env_remove("TEXO_HOME")
        .env_remove("TEXO_SESSION")
        .output().unwrap();
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    assert!(root.join("run/broker.sock").exists());
    assert!(!old.exists());
    drop(cleanup);
}
