use std::fs;
use std::process::Command;

use texo_storage::{Store, put};
use serde_json::{Value, json};

#[test]
fn saved_route_uses_current_machine_label_and_keeps_stable_machine() {
    let home = tempfile::tempdir_in("/tmp").unwrap();
    let store = Store::open(
        &home.path().join("agent-resources.sqlite3"),
        "texo-agent-resources-v1",
    )
    .unwrap();
    let route = json!({"machine":"core-fixture","status":"selected"});
    put(
        store.connection(),
        "routes",
        "request",
        &serde_json::to_vec(&route).unwrap(),
        0,
    )
    .unwrap();
    for label in ["工作室", "实验室"] {
        fs::write(
            home.path().join("remote-labels.json"),
            json!({"core-fixture":label}).to_string(),
        )
        .unwrap();
        let output = Command::new(env!("CARGO_BIN_EXE_texo"))
            .args(["session", "resources", "route", "request"])
            .env("TEXO_HOME", home.path())
            .output()
            .unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        let result: Value = serde_json::from_slice(&output.stdout).unwrap();
        assert_eq!(result["route"]["machine"], "core-fixture");
        assert_eq!(result["route"]["display_name"], label);
    }
}

#[tokio::test]
async fn selected_broker_reports_its_label_in_text_and_json() {
    use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
    let home = tempfile::tempdir_in("/tmp").unwrap();
    let machine = "lab";
    let target = "core-fixture";
    let label = "机房";
    fs::write(
        home.path().join("remote-labels.json"),
        json!({target:label}).to_string(),
    )
    .unwrap();
    fs::write(
        home.path().join("remotes.json"),
        json!({"remotes":[{"name":machine,"host":format!("relay:{target}"),"auto":false}]})
            .to_string(),
    )
    .unwrap();
    let run = home.path().join("run");
    fs::create_dir(&run).unwrap();
    let server =
        tokio::net::UnixListener::bind(texo_proto::paths::remote_socket_in(&run, machine)).unwrap();
    let responder = tokio::spawn(async move {
        loop {
            let (stream, _) = server.accept().await.unwrap();
            let (reader, mut writer) = stream.into_split();
            let mut lines = BufReader::new(reader).lines();
            while let Some(line) = lines.next_line().await.unwrap() {
                let request: Value = serde_json::from_str(&line).unwrap();
                let mut response = match request["req"].as_str().unwrap() {
                    "hello" => json!({"res":"hello","build":texo_proto::BUILD_SHA,"pid":42}),
                    "list_sessions" => json!({"res":"sessions","sessions":[{
                        "id":"abc","title":"任务","created_at":1,"state":"idle","liveness":"restorable",
                        "kind":"terminal","command":[],"cwd":"/tmp"
                    }]}),
                    op => panic!("unexpected request {op}"),
                };
                response["seq"] = request["seq"].clone();
                writer
                    .write_all(format!("{response}\n").as_bytes())
                    .await
                    .unwrap();
            }
        }
    });
    for args in [
        &["ls"][..],
        &["session", "ls"],
        &["session", "show", "abc"],
        &["doctor"],
    ] {
        for json_output in [false, true] {
            let mut cmd = tokio::process::Command::new(env!("CARGO_BIN_EXE_texo"));
            cmd.env("TEXO_HOME", home.path())
                .args(["--remote", machine])
                .args(args);
            if json_output {
                cmd.arg("--json");
            }
            let output = tokio::time::timeout(std::time::Duration::from_secs(10), cmd.output())
                .await
                .unwrap()
                .unwrap();
            assert!(
                output.status.success(),
                "{args:?} {}",
                String::from_utf8_lossy(&output.stderr)
            );
            let text = String::from_utf8(output.stdout).unwrap();
            assert!(
                text.contains(machine) && text.contains(label),
                "{args:?} {text}"
            );
            if json_output {
                let response: Value = serde_json::from_str(&text).unwrap();
                let row = response["sessions"]
                    .get(0)
                    .or(response.get("session"))
                    .unwrap_or(&response);
                assert_eq!(row["machine"], machine);
                assert_eq!(row["display_name"], label);
                if args != ["doctor"] {
                    assert_eq!(row["id"], "abc");
                }
            }
        }
    }
    responder.abort();
}

fn isolated_output(home: &std::path::Path, args: &[&str]) -> std::process::Output {
    Command::new(env!("CARGO_BIN_EXE_texo"))
        .args(args)
        .env("TEXO_HOME", home)
        .env("HOME", home)
        .env("CODEX_HOME", home.join("codex"))
        .output()
        .unwrap()
}

#[test]
fn bare_resource_query_shows_the_saved_resource_in_both_formats() {
    let home = tempfile::tempdir_in("/tmp").unwrap();
    let store = Store::open(
        &home.path().join("agent-resources.sqlite3"),
        "texo-agent-resources-v1",
    )
    .unwrap();
    let probe = json!({"machine":"lab","cwd":"/work","agent":"codex","installed":false,
        "checked_at":1,"active":0,"probe_ms":1,"reason":"机器未连接"});
    put(
        store.connection(),
        "resources",
        "lab",
        &serde_json::to_vec(&probe).unwrap(),
        0,
    )
    .unwrap();
    fs::write(
        home.path().join("remote-labels.json"),
        json!({"lab":"实验室"}).to_string(),
    )
    .unwrap();
    let text = isolated_output(home.path(), &["session", "resources"]);
    assert!(
        text.status.success(),
        "{}",
        String::from_utf8_lossy(&text.stderr)
    );
    let text = String::from_utf8(text.stdout).unwrap();
    for field in ["实验室", "lab", "codex", "/work", "机器未连接"] {
        assert!(text.contains(field), "{text}");
    }
    let json_output = isolated_output(home.path(), &["session", "resources", "--json"]);
    let listing = isolated_output(home.path(), &["session", "resources", "list"]);
    assert!(json_output.status.success() && listing.status.success());
    assert_eq!(json_output.stdout, listing.stdout);
    let body: Value = serde_json::from_slice(&json_output.stdout).unwrap();
    assert_eq!(body["resources"][0]["resource"]["machine"], "lab");
    assert_eq!(body["resources"][0]["resource"]["display_name"], "实验室");
}

#[test]
fn stopped_local_broker_still_reports_configured_machine_labels() {
    let home = tempfile::tempdir_in("/tmp").unwrap();
    fs::write(
        home.path().join("remotes.json"),
        json!({"remotes":[{"name":"lab","host":"relay:core-fixture","auto":false}]}).to_string(),
    )
    .unwrap();
    fs::write(
        home.path().join("remote-labels.json"),
        json!({"core-fixture":"机房"}).to_string(),
    )
    .unwrap();
    let text = isolated_output(home.path(), &["doctor"]);
    assert!(text.status.success());
    let text = String::from_utf8(text.stdout).unwrap();
    assert!(
        text.contains("Not running (no listener on socket)") && text.contains("机房 [lab]"),
        "{text}"
    );
    let json_output = isolated_output(home.path(), &["doctor", "--json"]);
    assert!(json_output.status.success());
    let body: Value = serde_json::from_slice(&json_output.stdout).unwrap();
    assert!(body["broker"].is_null());
    assert_eq!(
        body["remotes"][0],
        json!({"name":"lab","display_name":"机房"})
    );
    assert!(!home.path().join("run/broker.sock").exists());
}
