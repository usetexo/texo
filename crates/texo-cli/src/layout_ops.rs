//! Forward commands to the single local account-replica host. Never mutate its
//! compatibility cache: doing so bypasses the authenticated journal and outbox.
use anyhow::{Context, Result, bail};
pub use texo_layout::layout::LayoutOp;
use serde_json::Value;
use std::io::{BufRead, BufReader, Read, Write};
use std::os::unix::net::UnixStream;
use std::time::Duration;

#[derive(Debug)]
pub struct Rejected(pub String);
impl std::fmt::Display for Rejected {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(f)
    }
}
impl std::error::Error for Rejected {}

/// The local GUI host accepted the connection but stayed silent past the
/// deadline: its main actor is busy (startup sweep or sync), not absent or
/// too old. Keep this distinct from a missing/legacy host so the CLI cannot
/// blame client version or account replica state for a temporary stall.
/// 2026-11-25/26: the debounce vault read pinned the main actor onto the
/// vault's writer lock for minutes; `texo session show` then reported
/// `os error 35` under the old version/account wording.
#[derive(Debug)]
struct LocalHostBusy;
impl std::fmt::Display for LocalHostBusy {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Local texo client connected but did not respond before the deadline")
    }
}
impl std::error::Error for LocalHostBusy {}

fn local_host_busy(mutation: bool) -> anyhow::Error {
    anyhow::Error::new(LocalHostBusy).context(if mutation {
        "Local texo client is busy (possibly organizing startup data or syncing; large histories may take several minutes initially); modification outcome unknown. Query the object later to confirm; do not retry blindly"
    } else {
        "Local texo client is busy (possibly organizing startup data or syncing; large histories may take several minutes initially); query incomplete. Retry later; no client version check is needed"
    })
}

pub fn apply(op: LayoutOp) -> Result<Value> {
    exchange(&serde_json::to_value(op)?, true)
}

/// Read the live owning Model, never the potentially stale compatibility file.
pub fn query() -> Result<Value> {
    contextualize_query(exchange(&serde_json::json!({"op":"query"}), false))
}

/// A silent local host is a busy host, not a version or account problem.
/// Keep the legacy guidance only for failures that actually look like a
/// missing or incompatible management client.
fn contextualize_query(result: Result<Value>) -> Result<Value> {
    result.map_err(
        |error| match error.is::<LocalHostBusy>() || error.is::<Rejected>() {
            true => error,
            false => error.context(
                "Workspace queries require a local texo client with management command support; check the client version and account replica status",
            ),
        },
    )
}

pub(crate) fn uses_core_host() -> bool {
    uses_core_host_at(&texo_proto::paths::root())
}

fn uses_core_host_at(root: &std::path::Path) -> bool {
    let path = root.join("run/layout.sock");
    std::env::var_os("TEXO_CORE_LAYOUT_HOST").is_some_and(|v| v == "1") || !path.exists()
}

pub(crate) fn exchange(request: &Value, mutation: bool) -> Result<Value> {
    exchange_at(&texo_proto::paths::root(), request, mutation)
}

fn exchange_at(root: &std::path::Path, request: &Value, mutation: bool) -> Result<Value> {
    if uses_core_host_at(root) {
        let result = try_engine_broker(root, request)
            .unwrap_or_else(|| crate::layout_host::handle_at(root, request));
        return result.and_then(|value| check_fallback_layout(root, request, value));
    }
    let path = root.join("run/layout.sock");
    let mut socket = UnixStream::connect(&path)
        .context("Local account replica host is not connected; open the local texo client and retry. Layout unchanged")?;
    socket.set_read_timeout(Some(Duration::from_secs(30)))?;
    socket.set_write_timeout(Some(Duration::from_secs(10)))?;
    let mut request = serde_json::to_vec(request)?;
    request.push(b'\n');
    socket
        .write_all(&request)
        .context("Core request transport incomplete; for modifications, query the object to confirm the outcome; do not retry blindly")?;
    let mut line = String::new();
    match BufReader::new(socket)
        .take(16 * 1024 * 1024)
        .read_line(&mut line)
    {
        Ok(_) => {}
        // Read timeout surfaces as WouldBlock (macOS os error 35). The host
        // accepted the connection, so it exists and speaks this protocol; it
        // is just too busy to answer right now.
        Err(error)
            if matches!(
                error.kind(),
                std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
            ) =>
        {
            return Err(local_host_busy(mutation));
        }
        Err(error) => {
            return Err(error).context(if mutation {
                "Core modification outcome unknown; query the object to confirm; do not retry blindly"
            } else {
                "Core query incomplete"
            });
        }
    }
    let response: Value =
        serde_json::from_str(&line).context("Core command outcome not confirmed; check the layout before proceeding")?;
    if let Some(error) = response["error"].as_str() {
        if response["outcome"] == "rejected" {
            return Err(Rejected(error.to_string()).into());
        }
        bail!("{error}")
    }
    anyhow::ensure!(response["version"] == 1, "Incompatible Core command response version");
    response
        .get("value")
        .cloned()
        .context("Core did not return a business projection")
}

fn check_fallback_layout(root: &std::path::Path, request: &Value, value: Value) -> Result<Value> {
    // Both are reads: refusing capabilities also prevents session set from
    // preparing a write against an empty Core projection during GUI handoff.
    let layout = if request["op"] == "query" {
        Some(&value)
    } else if request["op"] == "layout_transaction" && request["action"] == "capabilities" {
        value.get("layout")
    } else {
        None
    };
    if let Some(layout) = layout.filter(|v| v["list"].is_array()) {
        // A still-running older Engine can answer before the new GUI takes
        // over. Its hard-coded `local` identity turns our own sessions into
        // remote IDs in an otherwise nonempty tree. Never expose that as
        // unowned sessions or prepare a write from it.
        let local_prefix = format!("@{}/", texo_proto::paths::layout_machine_in(root));
        if layout["list"]
            .as_array()
            .into_iter()
            .flatten()
            .any(|workspace| {
                workspace["members"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .any(|id| id.starts_with(&local_prefix))
            })
        {
            return Err(Rejected(
                "Layout is loading: layout host has not adopted the local identity. Layout not confirmed and no write performed; retry later."
                    .into(),
            )
            .into());
        }
        if !crate::workspaces_store::has_layout_content(layout)
            && crate::workspaces_store::has_stored_layout_content(root).ok() != Some(false)
        {
            return Err(Rejected(
                "Layout is loading: empty projection is not yet consistent with local layout. Layout not confirmed and no write performed; retry later."
                    .into(),
            )
            .into());
        }
    }
    Ok(value)
}

/// Prefer the running single-writer `texo engine` over `broker.sock` when available.
/// Returns `None` if no local engine is running or if it predates `engine_layout`,
/// allowing transparent fallback to direct `layout_host::handle_at`.
fn try_engine_broker(root: &std::path::Path, request: &Value) -> Option<Result<Value>> {
    let broker_sock = root.join("run/broker.sock");
    let mut stream = UnixStream::connect(&broker_sock).ok()?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(30)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(10)));
    let req = if request.get("op").and_then(Value::as_str) == Some("query") {
        texo_proto::broker::Envelope::new(1, texo_proto::broker::Request::EngineLayoutQuery)
    } else {
        texo_proto::broker::Envelope::new(
            1,
            texo_proto::broker::Request::EngineLayoutCommand {
                request: request.clone(),
            },
        )
    };
    let mut payload = serde_json::to_vec(&req).ok()?;
    payload.push(b'\n');
    if stream.write_all(&payload).is_err() {
        return None;
    }
    let mut line = String::new();
    if BufReader::new(stream)
        .take(16 * 1024 * 1024)
        .read_line(&mut line)
        .is_err()
    {
        return None;
    }
    let reply: texo_proto::broker::Envelope<texo_proto::broker::Response> =
        serde_json::from_str(&line).ok()?;
    match reply.body {
        texo_proto::broker::Response::EngineLayout { value, .. } => Some(Ok(value)),
        texo_proto::broker::Response::Error { message } if message.contains("unknown variant") => {
            None
        }
        texo_proto::broker::Response::Error { message } => Some(Err(anyhow::anyhow!("{message}"))),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn empty_layout() -> Value {
        json!({"currentID":"w", "list":[{"id":"w", "name":"Default", "members":[], "layout":{"folders":[],"placement":{}}}]})
    }

    fn save_seed(root: &std::path::Path, members: Value) -> texo_storage::Store {
        let mut store =
            texo_storage::Store::open(&root.join("workspaces.sqlite3"), "workspaces").unwrap();
        store.transaction(|tx| {
            texo_storage::set_meta(tx, "imported", b"1")?;
            let workspace = json!({"id":"w","name":"Preserve","members":members,"layout":{"folders":[],"placement":{}}});
            texo_storage::put(tx, "workspace", "w", &serde_json::to_vec(&workspace)?, 0)
        }).unwrap();
        store
    }

    #[test]
    fn empty_core_fallback_refuses_query_and_write_capabilities_over_content() {
        let root = tempfile::tempdir().unwrap();
        let _store = save_seed(root.path(), json!(["session"]));
        for (request, value) in [
            (json!({"op":"query"}), empty_layout()),
            (
                json!({"op":"layout_transaction","action":"capabilities"}),
                json!({"layout":empty_layout()}),
            ),
        ] {
            let rejected = check_fallback_layout(root.path(), &request, value).unwrap_err();
            assert!(rejected.is::<Rejected>());
            assert!(format!("{rejected:#}").contains("Layout is loading"));
        }
        let loaded = crate::workspaces_store::load(root.path()).unwrap().unwrap();
        assert_eq!(loaded["list"][0]["members"], json!(["session"]));
    }

    #[test]
    fn missing_native_socket_routes_through_guard_when_core_was_seeded_empty() {
        let root = tempfile::tempdir().unwrap();
        let query = json!({"op":"query"});
        let initial = exchange_at(root.path(), &query, false).unwrap();
        assert!(!crate::workspaces_store::has_layout_content(&initial));
        let _store = save_seed(root.path(), json!(["session"]));
        for request in [
            query,
            json!({"op":"layout_transaction","action":"capabilities"}),
        ] {
            let error = exchange_at(root.path(), &request, false).unwrap_err();
            assert!(error.is::<Rejected>(), "{error:#}");
        }
        assert_eq!(
            crate::workspaces_store::load(root.path()).unwrap().unwrap()["list"][0]["members"],
            json!(["session"])
        );
    }

    #[test]
    fn missing_native_socket_checks_empty_and_wrong_identity_engine_answers() {
        let root = tempfile::tempdir().unwrap();
        std::fs::write(
            root.path().join("machine-id"),
            "00000000-0002-4000-8000-000000000002\n",
        )
        .unwrap();
        let _store = save_seed(root.path(), json!(["session"]));
        std::fs::create_dir_all(root.path().join("run")).unwrap();
        let listener =
            std::os::unix::net::UnixListener::bind(root.path().join("run/broker.sock")).unwrap();
        let engine = std::thread::spawn(move || {
            for index in 0..4 {
                let (mut stream, _) = listener.accept().unwrap();
                let mut line = String::new();
                BufReader::new(stream.try_clone().unwrap())
                    .read_line(&mut line)
                    .unwrap();
                let request: texo_proto::broker::Envelope<texo_proto::broker::Request> =
                    serde_json::from_str(&line).unwrap();
                let layout = if index < 2 {
                    empty_layout()
                } else {
                    json!({"list":[{"id":"w","members":["@mac-000000000002/session"],
                        "layout":{"folders":[{"id":"f","name":"Review"}]}}]})
                };
                let value = match request.body {
                    texo_proto::broker::Request::EngineLayoutQuery => layout,
                    texo_proto::broker::Request::EngineLayoutCommand { request } => {
                        assert_eq!(request["action"], "capabilities");
                        json!({"layout": layout})
                    }
                    _ => panic!("unexpected engine request"),
                };
                let reply = texo_proto::broker::Envelope::new(
                    1,
                    texo_proto::broker::Response::EngineLayout { value, revision: 0 },
                );
                let mut bytes = serde_json::to_vec(&reply).unwrap();
                bytes.push(b'\n');
                stream.write_all(&bytes).unwrap();
            }
        });
        for request in [
            json!({"op":"query"}),
            json!({"op":"layout_transaction","action":"capabilities"}),
            json!({"op":"query"}),
            json!({"op":"layout_transaction","action":"capabilities"}),
        ] {
            assert!(
                exchange_at(root.path(), &request, false)
                    .unwrap_err()
                    .is::<Rejected>()
            );
        }
        engine.join().unwrap();
    }

    #[test]
    fn verified_empty_and_fresh_roots_allow_empty_fallback() {
        let root = tempfile::tempdir().unwrap();
        let request = json!({"op":"query"});
        assert_eq!(
            check_fallback_layout(root.path(), &request, empty_layout()).unwrap(),
            empty_layout()
        );
        let _store = save_seed(root.path(), json!([]));
        assert_eq!(
            check_fallback_layout(root.path(), &request, empty_layout()).unwrap(),
            empty_layout()
        );
    }

    #[test]
    fn empty_fallback_refuses_missing_migrated_database() {
        let root = tempfile::tempdir().unwrap();
        std::fs::write(root.path().join("workspaces.sqlite3.migrated"), b"preserve").unwrap();
        assert!(
            check_fallback_layout(root.path(), &json!({"op":"query"}), empty_layout())
                .unwrap_err()
                .is::<Rejected>()
        );
        assert!(!root.path().join("workspaces.sqlite3").exists());
    }

    #[test]
    fn empty_fallback_cannot_treat_unreadable_legacy_layout_as_empty() {
        let root = tempfile::tempdir().unwrap();
        let legacy = root.path().join("workspaces.json");
        std::fs::write(&legacy, b"{}").unwrap();
        assert!(
            check_fallback_layout(root.path(), &json!({"op":"query"}), empty_layout())
                .unwrap_err()
                .is::<Rejected>()
        );
        assert_eq!(std::fs::read(&legacy).unwrap(), b"{}");
    }

    #[test]
    fn nonempty_answers_and_historical_receipts_do_not_read_disk() {
        let root = tempfile::tempdir().unwrap();
        std::fs::write(root.path().join("workspaces.sqlite3"), b"unreadable").unwrap();
        let mut layout = empty_layout();
        layout["list"][0]["members"] = json!(["session"]);
        assert_eq!(
            check_fallback_layout(root.path(), &json!({"op":"query"}), layout.clone()).unwrap(),
            layout
        );
        let receipt = json!({"outcome":"saved", "layout":empty_layout()});
        assert_eq!(
            check_fallback_layout(
                root.path(),
                &json!({"op":"layout_transaction","action":"query"}),
                receipt.clone()
            )
            .unwrap(),
            receipt
        );
    }

    #[test]
    fn empty_witness_reads_committed_snapshot_without_waiting_for_writer() {
        let root = tempfile::tempdir().unwrap();
        let mut writer = save_seed(root.path(), json!([]));
        writer
            .transaction(|tx| {
                texo_storage::put(tx, "folder", "pending", b"{}", 0)?;
                assert!(!crate::workspaces_store::has_stored_layout_content(
                    root.path()
                )?);
                Ok(())
            })
            .unwrap();
        assert!(crate::workspaces_store::has_stored_layout_content(root.path()).unwrap());
    }

    #[test]
    fn loading_rejection_does_not_claim_client_version_is_wrong() {
        let error = contextualize_query(Err(Rejected("Layout is loading".into()).into())).unwrap_err();
        assert!(error.is::<Rejected>());
        assert!(!format!("{error:#}").contains("check the client version"));
    }

    #[test]
    fn startup_rejects_old_engine_identity_before_show_or_tag_preparation() {
        let root = tempfile::tempdir().unwrap();
        std::fs::write(
            root.path().join("machine-id"),
            "00000000-0002-4000-8000-000000000002\n",
        )
        .unwrap();
        let _store = save_seed(root.path(), json!(["session"]));
        let wrong = json!({"currentID":"w","list":[{"id":"w","members":["@mac-000000000002/session"],
            "layout":{"folders":[{"id":"f","name":"Review"}],"placement":{"@mac-000000000002/session":"f"}}}]});
        for (request, value) in [
            (json!({"op":"query"}), wrong.clone()),
            (
                json!({"op":"layout_transaction","action":"capabilities"}),
                json!({"layout":wrong}),
            ),
        ] {
            let error = check_fallback_layout(root.path(), &request, value).unwrap_err();
            assert!(error.is::<Rejected>());
            assert!(format!("{error:#}").contains("Layout is loading"));
        }
        assert_eq!(
            crate::workspaces_store::load(root.path()).unwrap().unwrap()["list"][0]["members"],
            json!(["session"])
        );
    }

    #[test]
    fn fallback_identity_guard_preserves_other_machines_and_historical_receipts() {
        let root = tempfile::tempdir().unwrap();
        std::fs::write(
            root.path().join("machine-id"),
            "00000000-0002-4000-8000-000000000002\n",
        )
        .unwrap();
        let layout = json!({"list":[{"id":"w","members":["session","@other-mac/session",
            "@00000000-0002-4000-8000-000000000002/session"]}]});
        assert_eq!(
            check_fallback_layout(root.path(), &json!({"op":"query"}), layout.clone()).unwrap(),
            layout
        );
        let receipt = json!({"outcome":"saved","layout":{"list":[{"id":"w","members":["@mac-000000000002/session"]}]}});
        assert_eq!(
            check_fallback_layout(
                root.path(),
                &json!({"op":"layout_transaction","action":"query"}),
                receipt.clone()
            )
            .unwrap(),
            receipt
        );
    }

    #[test]
    fn silent_host_is_busy_not_version_or_account_trouble() {
        // A 30s read timeout surfaces as WouldBlock (macOS os error 35) once the
        // host has already accepted the connection.
        let busy = local_host_busy(false);
        let text = format!("{busy:#}");
        assert!(busy.downcast_ref::<LocalHostBusy>().is_some(), "{text}");
        assert!(text.contains("busy"), "{text}");
        assert!(text.contains("Retry later"), "{text}");
        assert!(!text.contains("check the client version"), "{text}");
        assert!(!text.contains("account replica"), "{text}");
    }

    #[test]
    fn busy_host_keeps_unknown_mutation_semantics() {
        let busy = local_host_busy(true);
        let text = format!("{busy:#}");
        assert!(text.contains("modification outcome unknown"), "{text}");
        assert!(text.contains("do not retry blindly"), "{text}");
    }

    #[test]
    fn query_keeps_legacy_guidance_only_for_other_failures() {
        let busy = contextualize_query(Err(local_host_busy(false))).unwrap_err();
        let busy_text = format!("{busy:#}");
        assert!(busy_text.contains("busy"), "{busy_text}");
        assert!(!busy_text.contains("check the client version"), "{busy_text}");

        let other = contextualize_query(Err(anyhow::Error::new(std::io::Error::new(
            std::io::ErrorKind::ConnectionReset,
            "connection reset",
        ))))
        .unwrap_err();
        let other_text = format!("{other:#}");
        assert!(
            other_text.contains("Workspace queries require a local texo client with management command support"),
            "{other_text}"
        );
        assert!(
            other_text.contains("check the client version and account replica status"),
            "{other_text}"
        );
        assert!(other.downcast_ref::<LocalHostBusy>().is_none());
    }
}
