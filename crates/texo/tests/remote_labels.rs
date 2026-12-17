//! Exercise the installed CLI contract against a broker predating display_name.
use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::process::Command;

#[test]
fn renamed_remote_is_visible_in_text_and_json_from_an_old_broker() {
    let root = tempfile::tempdir_in("/tmp").unwrap();
    let run = root.path().join("run");
    std::fs::create_dir(&run).unwrap();
    let listener = UnixListener::bind(run.join("broker.sock")).unwrap();
    let name = "lab";
    std::fs::write(
        root.path().join("remotes.json"),
        r#"{"remotes":[{"name":"lab","host":"relay:mac-000000000001","auto":false}]}"#,
    )
    .unwrap();
    std::fs::write(
        root.path().join("remote-labels.json"),
        r#"{"mac-000000000001":"另一台机器","relay:mac-000000000001":"  书房  ","legacy@relay:mac-000000000001":"旧工作站"}"#,
    )
    .unwrap();
    let labels = texo_proto::remote::RemoteLabels::load_in(root.path());
    let unknown_target: texo_proto::remote::RemoteSpec = serde_json::from_value(serde_json::json!({
        "name":"mac-000000000001","host":"relay:new-target","auto":false
    }))
    .unwrap();
    assert_eq!(labels.for_spec(&unknown_target), None);
    let legacy = texo_proto::remote::RemoteSpec {
        name: "legacy".into(),
        host: "relay:mac-000000000001".into(),
        ..unknown_target
    };
    assert_eq!(labels.for_spec(&legacy), Some("旧工作站"));
    let broker = std::thread::spawn(move || {
        for _ in 0..2 {
            let (mut stream, _) = listener.accept().unwrap();
            for line in BufReader::new(stream.try_clone().unwrap()).lines() {
                let request: serde_json::Value = serde_json::from_str(&line.unwrap()).unwrap();
                let mut reply = match request["req"].as_str().unwrap() {
                    "hello" => serde_json::json!({"res":"error","message":"legacy"}),
                    "list_remotes" => serde_json::json!({"res":"remotes","remotes":[{
                        "name":name,"host":"relay:mac-000000000001","auto":false,
                        "state":"down","socket":"/tmp/unused"
                    }]}),
                    other => panic!("unexpected request {other}"),
                };
                reply["seq"] = request["seq"].clone();
                writeln!(stream, "{reply}").unwrap();
            }
        }
    });
    for json in [false, true] {
        let mut command = Command::new(env!("CARGO_BIN_EXE_texo"));
        command.env("TEXO_HOME", root.path()).args(["remote", "ls"]);
        if json {
            command.arg("--json");
        }
        let result = command.output().unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
        let output = String::from_utf8(result.stdout).unwrap();
        if json {
            let rows: serde_json::Value = serde_json::from_str(&output).unwrap();
            assert_eq!(rows[0]["name"], name);
            assert_eq!(rows[0]["display_name"], "书房");
        } else {
            assert!(output.contains(&format!("书房 [{name}]")), "{output}");
        }
    }
    broker.join().unwrap();
}
