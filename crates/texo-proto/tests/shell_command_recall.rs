use serde_json::json;
use texo_proto::Session;

#[test]
fn full_command_survives_session_round_trip() {
    let commands = json!([{"command":"FOO='a b' python3 app.py | tee out.log\nprintf '你好\\n'", "cwd":"/work/a b", "started_at":1796400000}]);
    let session: Session = serde_json::from_value(json!({
        "id":"recall1", "kind":"terminal", "command":[], "cwd":"/work/a b",
        "title":"shell", "created_at":1, "state":"idle", "liveness":"restorable", "shell_commands":commands
    })).unwrap();
    assert_eq!(serde_json::to_value(session).unwrap()["shell_commands"], commands);
}
