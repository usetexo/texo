//! Production delegation gateway. Runtime journals own acceptance and results;
//! SQLite reservations prevent a disconnect from silently duplicating a task.
use crate::agent_history::HistoryCache;
use texo_subscription as automation_risk;
use anyhow::{Context, Result, ensure};
use texo_proto::{
    SessionId,
    agent_session::{Action, valid_request_id},
    attach::ClientFrame,
};
use serde_json::{Value, json};
use std::path::Path;
use tokio::{
    io::AsyncWriteExt,
    net::UnixStream,
    time::{Duration, Instant},
};

fn receipts(root: &Path) -> Result<texo_storage::Store> {
    texo_storage::Store::open(&root.join("agent-requests.sqlite3"), "agent-requests")
}

fn snapshot(cache: &HistoryCache, path: &Path) -> Result<Value> {
    cache.read(path, None, None, None)
}

fn state<'a>(snapshot: &'a Value, kind: &str) -> Option<&'a Value> {
    snapshot["state"]
        .as_array()?
        .iter()
        .rev()
        .find(|e| e["type"] == kind)
}

async fn ready(cache: &HistoryCache, path: &Path, sending_prompt: bool) -> Result<Value> {
    let until = Instant::now() + Duration::from_secs(15);
    loop {
        if let Ok(value) = snapshot(cache, path) {
            if let Some(start) = state(&value, "session_started") {
                ensure!(
                    start["capabilities"]
                        .as_array()
                        .is_some_and(|a| a.iter().any(|v| v == "session_control_v1")),
                    "This agent does not support reliable task delivery; create or restart a session using the latest texo-agent / Codex"
                );
                // The native agent publishes its provider just after session_started.
                // Wait for its configuration outcome before checking automated delivery.
                let awaiting_config = sending_prompt && start["agent"] == "texo-agent"
                    && ["configuration_applied", "configuration_required", "configuration_error"]
                        .iter().all(|kind| state(&value, kind).is_none());
                if !awaiting_config || Instant::now() >= until {
                    return Ok(value);
                }
            }
        }
        ensure!(
            Instant::now() < until,
            "Agent is not ready; session preserved. Query the original session instead of creating another"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

pub(crate) struct Drain(tokio::task::JoinHandle<()>);
impl Drop for Drain {
    fn drop(&mut self) {
        self.0.abort();
    }
}

pub(crate) async fn deliver(socket: &Path, message: Value) -> Result<Drain> {
    let stream = UnixStream::connect(socket)
        .await
        .context("Agent is not running; task not delivered")?;
    let (mut read, mut write) = stream.into_split();
    // Drain history concurrently with writing: either socket direction may fill.
    let drain = Drain(tokio::spawn(async move {
        let _ = tokio::io::copy(&mut read, &mut tokio::io::sink()).await;
    }));
    let input = ClientFrame::Input(format!("{message}\n").into_bytes()).to_bytes();
    tokio::time::timeout(Duration::from_secs(5), write.write_all(&input))
        .await
        .context("Task delivery outcome is unknown; query the same request ID instead of resending")??;
    // Half-close only our writer; keep reading until the runtime records receipt.
    write.shutdown().await?;
    Ok(drain)
}

pub(super) async fn model_control(
    root: &Path, session: &SessionId, socket: Option<&Path>, generation: Option<&str>,
    cache: &HistoryCache, action: Action,
) -> Result<Value> {
    let path = root.join("agents").join(session.as_str()).join("events.jsonl");
    let snapshot = |operation: Option<&str>| -> Result<Value> {
        let mut result = cache.model_control(&path, operation, generation)?;
        result["session_id"] = json!(session);
        Ok(result)
    };
    let Action::SetModel { model, effort } = action else {
        return snapshot(None);
    };
    ensure!(model.is_some() || effort.is_some(), "Specify model or effort");
    ensure!(model.iter().chain(effort.iter()).all(|s| !s.trim().is_empty() && s.len() <= 128),
        "Model and effort must be nonempty values of 1 to 128 bytes");

    let until = Instant::now() + Duration::from_secs(10);
    loop {
        let mut result = snapshot(None)?;
        if result["status"] == "unsupported" {
            result["reason"] = json!("runtime_lacks_model_control");
            return Ok(result);
        }
        if let Some(socket) = socket.filter(|_| result["status"] == "ready") {
            let operation = texo_proto::creation::Intent::new(None, None).request_id;
            let delivery = deliver(socket, json!({
                "type":"select_model_exact", "model":model, "effort":effort, "operation_id":operation,
                "journal_generation":generation,
            })).await;
            let until = Instant::now() + Duration::from_secs(5);
            loop {
                let mut result = snapshot(Some(&operation))?;
                if let Some(status) = result["receipt"]["status"].as_str() {
                    result["status"] = json!(status);
                    return Ok(result);
                }
                if delivery.is_err() || Instant::now() >= until {
                    result["status"] = json!("unconfirmed");
                    result["reason"] = json!("selection_receipt_unavailable");
                    return Ok(result);
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        }
        if socket.is_none() || Instant::now() >= until {
            result["reason"] = json!(if socket.is_none() {"runtime_stopped"} else {"catalog_unavailable"});
            return Ok(result);
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

async fn receipt(cache: &HistoryCache, path: &Path, id: &str) -> Result<Value> {
    let until = Instant::now() + Duration::from_secs(2);
    loop {
        let mut result = cache.task(path, Some(id))?;
        if result["accepted"] == true || result["status"] == "rejected" {
            return Ok(result);
        }
        if Instant::now() >= until {
            result["status"] = json!("unknown");
            result["request_id"] = json!(id);
            return Ok(result);
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

pub async fn run(
    root: &Path,
    session: &SessionId,
    socket: Option<&Path>,
    cache: &HistoryCache,
    sending: &tokio::sync::Mutex<()>,
    action: Action,
) -> Result<Value> {
    let path = root
        .join("agents")
        .join(session.as_str())
        .join("events.jsonl");
    if matches!(action,Action::Observe) {anyhow::bail!("Observation is served by the Core metadata cache");}
    if let Action::Read { request_id } = action {
        if let Some(id) = &request_id {
            ensure!(valid_request_id(id), "Invalid request ID");
        }
        let mut result = if path.exists() { cache.task(&path, request_id.as_deref())? }
            else { json!({"status":"not_received","accepted":false,"finished":false,"verified":false}) };
        if let Some(id) = &request_id {
            let db = receipts(root)?;
            if result["accepted"] != true {
                if let Some(saved) = texo_storage::get(db.connection(), "requests", &format!("{session}:{id}"))? {
                    let saved: Value = serde_json::from_slice(&saved)?;
                    if result["status"] != "rejected" {
                        result["status"] = json!("unknown");
                    }
                    result["request_id"] = json!(id);
                    result["prompt"] = saved["text"].clone();
                    if matches!(saved["kind"].as_str(),Some("wake"|"team")) {
                        if let Some(negative)=cache.delivery(&path,id,saved["after"].as_u64().unwrap_or(0))? {
                            if negative["type"]=="wake_deferred" {result["status"]=json!("deferred");result["reason"]=negative["reason"].clone();}
                        }
                    }
                }
            }
        }
        result["session_id"] = json!(session);
        return Ok(result);
    }
    if let Action::Wake { request_id, text, after_sequence } = action {
        return wake(root, session, socket, cache, sending, request_id, text, after_sequence, "wake").await;
    }
    if let Action::TeamMessage { request_id, text, after_sequence } = action {
        return wake(root, session, socket, cache, sending, request_id, text, after_sequence, "team").await;
    }
    if let Action::TeamExit {request_id,after_sequence}=action {
        return wake(root,session,socket,cache,sending,request_id,String::new(),after_sequence,"exit").await;
    }
    let _guard = sending.lock().await;
    let sending_prompt = matches!(&action, Action::Send { .. } | Action::SendWithModel { .. });
    let before = ready(cache, &path, sending_prompt).await?;
    if let Action::SelectPermissionMode{mode}=&action {
        if state(&before,"permission_mode_selected").is_some_and(|e|e["mode"]==*mode && e["pending"]!=true) {return Ok(json!({"session_id":session,"configured":true,"permission_mode":mode,"policy_sequence":state(&before,"permission_mode_selected").map(|e|e["seq"].clone())}));}
    }
    let watermark = before["sequence"].as_u64().unwrap_or(0);
    let socket = socket.context("Agent stopped; session was not restarted and task was not replayed")?;
    let required_model = match &action {
        Action::SendWithModel { require_model, .. } => {
            ensure!(state(&before, "session_started").is_some_and(|start|
                start["capabilities"].as_array().is_some_and(|caps|
                    caps.iter().any(|c| c == texo_proto::agent_session::MODEL_CONTROL_FEATURE))),
                "Runtime does not support conditional model delivery; task not sent");
            Some(json!(require_model))
        }
        _ => None,
    };
    let (message, expected) = match action {
        Action::Send {
            request_id,
            text,
            allow_quota_override,
        }
        | Action::SendWithModel {
            request_id,
            text,
            allow_quota_override,
            ..
        } => {
            ensure!(
                state(&before, "configuration_required").is_none(),
                "Session has no model configured; task not sent"
            );
            ensure!(
                valid_request_id(&request_id),
                "Request ID must contain 1 to 64 letters, digits, hyphens or underscores"
            );
            ensure!(
                !text.trim().is_empty() && text.len() <= 128 * 1024,
                "Task body must be nonempty and at most 128 KiB"
            );
            if !allow_quota_override
                && before["state"].as_array().into_iter().flatten().any(|e| e["type"] == "session_started" && e["agent"] == "claude")
            {
                let usage=cache.task(&path,None)?;
                if let Some(reason) = texo_proto::teams::claude_quota_reason(&usage["quota"], texo_proto::now_millis()/1000) {
                    let hint = if reason == "claude_quota_stop_line" {
                        "wait for the quota window to reset, or retry with --allow-quota-override when explicitly authorized by the user"
                    } else {
                        "run texo session resources refresh --agent claude --cwd <absolute-task-directory> on the execution host, then retry this request ID after the panel observes the snapshot"
                    };
                    anyhow::bail!("Claude task was not sent: {reason}; {hint}");
                }
            }
            let key = format!("{session}:{request_id}");
            let mut db = receipts(root)?;
            if let Some(saved) = texo_storage::get(db.connection(), "requests", &key)? {
                let saved: Value = serde_json::from_slice(&saved)?;
                ensure!(
                    saved["text"] == text && required_model.as_ref().is_none_or(|model| saved["require_model"] == *model),
                    "Task body or model conditions differ for the same request ID; task not sent"
                );
                drop(_guard);
                let mut result = receipt(cache, &path, &request_id).await?;
                result["request_id"] = json!(request_id);
                result["session_id"] = json!(session);
                return Ok(result);
            }
            let agent = state(&before, "session_started").and_then(|e| e["agent"].as_str()).unwrap_or_default();
            let config = state(&before, "configuration_applied");
            let provider = automation_risk::configured_provider(config.and_then(|e| e["provider"].as_str()),
                config.and_then(|e| e["base_url"].as_str()));
            ensure!(agent != "texo-agent" || provider.is_some(), "Loading the built-in agent model configuration; retry shortly");
            automation_risk::require(root, agent, provider).await?;
            let last = cache.task(&path, None)?;
            ensure!(
                last["accepted"] != true || last["finished"] == true,
                "Previous task is still running; use read/wait before sending concurrent input"
            );
            // Reserve durably before the first byte can reach the runtime. A
            // crash before/after write is deliberately unknown, never replayed.
            let reserved = serde_json::to_vec(&json!({"text":text,"after":watermark,"require_model":required_model}))?;
            db.transaction(|tx| texo_storage::put(tx, "requests", &key, &reserved, 0))?;
            let mut prompt = json!({"type":"prompt","text":text,"request_id":request_id});
            if agent == "texo-agent" && state(&before, "session_started").is_some_and(|s|
                s["capabilities"].as_array().is_some_and(|caps| caps.iter().any(|c| c == "delegated_prompt_v1"))) {
                prompt["type"] = json!("delegated_prompt");
            }
            if let Some(model) = required_model {
                prompt["type"] = json!("prompt_with_model");
                prompt["require_model"] = model;
            }
            (prompt, Some(request_id))
        }
        Action::Configure {
            provider,
            base_url,
            model,
        } => {
            ensure!(
                !provider.is_empty() && !base_url.is_empty() && !model.is_empty(),
                "Provider, base URL and model must be specified"
            );
            (
                json!({"type":"configure","api_key":"","provider":provider,"base_url":base_url,"model":model,"save":false}),
                None,
            )
        }
        Action::RestoreTeamPermissions{mode,after_sequence} => {
            ensure!(state(&before,"session_started").is_some_and(|s|s["capabilities"].as_array().is_some_and(|caps|caps.iter().any(|c|c=="team_policy_cas_v1"))),"Runtime does not support conditional policy restoration");
            (json!({"type":"restore_team_permissions","mode":mode,"after_sequence":after_sequence}),None)
        }
        Action::SelectPermissionMode {mode} => {
            ensure!(!mode.is_empty() && mode.len()<=64,"Invalid permission mode");
            (json!({"type":"select_permission_mode","mode":mode,"remember":false}),None)
        }
        Action::SelectModel { model } => {
            ensure!(!model.trim().is_empty(), "Model must not be empty");
            (
                json!({"type":"select_model","model":model,"remember":false}),
                None,
            )
        }
        Action::Read { .. } | Action::Wake { .. } | Action::TeamMessage {..} | Action::TeamExit {..} | Action::Observe | Action::ReadModel | Action::SetModel { .. } => unreachable!(),
    };
    let delivery = deliver(socket, message.clone()).await;
    if let Err(error) = &delivery {
        if let Some(id) = &expected {
            return Ok(
                json!({"session_id":session,"request_id":id,"status":"unknown","accepted":false,"finished":false,"verified":false,"error":format!("{error:#}")}),
            );
        }
    }
    let _drain = delivery?;
    drop(_guard);
    let until = Instant::now() + Duration::from_secs(10);
    loop {
        if let Some(id) = &expected {
            let mut result = cache.task(&path, Some(id))?;
            if result["accepted"] == true || result["status"] == "rejected" {
                result["session_id"] = json!(session);
                return Ok(result);
            }
        } else {
            let current = snapshot(cache, &path)?;
            for e in current["state"]
                .as_array()
                .into_iter()
                .flatten()
                .chain(current["events"].as_array().into_iter().flatten())
            {
                if e["seq"].as_u64().unwrap_or(0) <= watermark {
                    continue;
                }
                if let Some(kind @ ("configuration_error" | "model_selection_error" | "permission_mode_error" | "protocol_error")) = e["type"].as_str() {
                    let setting = if kind == "permission_mode_error" { "permission mode" } else { "model" };
                    anyhow::bail!("Failed to set {setting}: {}", e["message"]);
                }
                if e["type"]=="team_policy_deferred" && message["type"]=="restore_team_permissions" {return Ok(json!({"configured":false,"reason":"policy_or_runtime_changed"}));}
                if matches!(message["type"].as_str(),Some("select_permission_mode"|"restore_team_permissions")) && e["type"]=="permission_mode_selected" && e["mode"]==message["mode"] && e["pending"]!=true {
                    return Ok(json!({"session_id":session,"configured":true,"permission_mode":message["mode"],"policy_sequence":e["seq"]}));
                }
                if (e["type"] == "configuration_applied" || (e["type"] == "model_selected" && e["pending"] != true))
                    && e["model"] == message["model"]
                {
                    if message["type"] == "configure"
                        && (e["provider"] != message["provider"]
                            || e["base_url"] != message["base_url"])
                    {
                        continue;
                    }
                    return Ok(json!({"session_id":session,"configured":true,"model":e["model"]}));
                }
            }
        }
        if Instant::now() >= until {
            return Ok(
                json!({"session_id":session,"request_id":expected,"status":"unknown","accepted":false,"finished":false,"configured":false,"verified":false}),
            );
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// A wake has a separate capability and an atomic runtime idle/cursor guard.
/// A confirmed deferral is retryable; silence/disconnect is deliberately unknown.
#[allow(clippy::too_many_arguments)]
async fn wake(root: &Path, session: &SessionId, socket: Option<&Path>, cache: &HistoryCache,
    sending: &tokio::sync::Mutex<()>, request: String, text: String, after: u64, kind: &str) -> Result<Value> {
    ensure!(valid_request_id(&request) && (kind=="exit" || !text.is_empty()) && text.len() <= 128*1024, "Invalid follow-up notification");
    let path = root.join("agents").join(session.as_str()).join("events.jsonl");
    let _guard = sending.lock().await;
    let mut db = receipts(root)?;
    let key = format!("{session}:{request}");
    if let Some(raw) = texo_storage::get(db.connection(), "requests", &key)? {
        let saved: Value = serde_json::from_slice(&raw)?;
        ensure!(saved["text"] == text && saved["kind"] == kind, "Notification content differs for the same ID");
        let result = cache.task(&path, Some(&request))?;
        if kind!="exit" && result["accepted"] == true { return Ok(result); }
        let after = saved["after"].as_u64().context("invalid wake reservation")?;
        if let Some(rejection) = cache.delivery(&path, &request, after)? {
            if kind=="exit" && rejection["type"]=="team_exited" {return Ok(json!({"status":"exited","accepted":true}));}
            if rejection["type"] == "wake_deferred" {
                db.transaction(|tx| texo_storage::remove(tx, "requests", &key))?;
                return Ok(json!({"status":"deferred","reason":rejection["reason"],"accepted":false}));
            }
        }
        return Ok(json!({"status":"unknown","accepted":false}));
    }
    let current = cache.task(&path, None)?;
    if !current["capabilities"].as_array().is_some_and(|v| v.iter().any(|x| x==match kind {"team"=>"team_message_v1","exit"=>"team_exit_v1",_=>"session_wake_v1"})) {
        return Ok(json!({"status":"unsupported","accepted":false}));
    }
    if kind != "exit" && let Err(error) = automation_risk::require(root, current["agent"].as_str().unwrap_or_default(), current["provider"].as_str()).await {
        return Ok(json!({"status":"deferred", "accepted":false, "reason":automation_risk::REASON, "message":format!("{error:#}")}));
    }
    if kind!="exit" && current["agent"]=="claude" {
        if let Some(reason)=texo_proto::teams::claude_quota_reason(&current["quota"],texo_proto::now_millis()/1000){return Ok(json!({"status":"deferred","accepted":false,"reason":reason}));}
    }
    if socket.is_none() || current["journal_sequence"] != after || current["accepted"] != true
        || current["finished"] != true || !current["pending"].as_array().is_none_or(Vec::is_empty) {
        return Ok(json!({"status":"deferred","accepted":false,"reason":"parent_not_idle"}));
    }
    let saved = serde_json::to_vec(&json!({"kind":kind,"text":text,"after":after}))?;
    db.transaction(|tx| texo_storage::put(tx,"requests",&key,&saved,0))?;
    let delivery = deliver(socket.unwrap(), json!({"type":match kind {"team"=>"team_message","exit"=>"team_exit",_=>"session_wake"},"request_id":request,"text":text,"after_sequence":after})).await;
    if delivery.is_err() { return Ok(json!({"status":"unknown","accepted":false})); }
    let _drain = delivery?;
    drop(_guard);
    let until = Instant::now() + Duration::from_secs(10);
    loop {
        let mut result = cache.task(&path, Some(&request))?;
        if kind!="exit" && result["accepted"] == true { result["session_id"]=json!(session); return Ok(result); }
        if let Some(rejection) = cache.delivery(&path, &request, after)? {
            if kind=="exit" && rejection["type"]=="team_exited" {return Ok(json!({"status":"exited","accepted":true}));}
            if rejection["type"] == "wake_deferred" {
                db.transaction(|tx| texo_storage::remove(tx,"requests",&key))?;
                return Ok(json!({"status":"deferred","reason":rejection["reason"],"accepted":false}));
            }
            return Ok(json!({"status":"unknown","accepted":false}));
        }
        if Instant::now() >= until { return Ok(json!({"status":"unknown","accepted":false})); }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::{io::AsyncReadExt, net::UnixListener};
    fn append(path: &Path, event: Value) {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .unwrap();
        writeln!(file, "{event}").unwrap();
    }
    fn setup(root: &Path, id: &SessionId) -> std::path::PathBuf {
        let path = root.join("agents").join(id.as_str()).join("events.jsonl");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        append(
            &path,
            json!({"type":"session_started","seq":1,"capabilities":["session_control_v1"]}),
        );
        path
    }
    async fn next_input(listener:&UnixListener)->Value {
        let (mut stream,_)=listener.accept().await.unwrap();let mut bytes=Vec::new();let mut chunk=[0u8;4096];
        loop { let n=stream.read(&mut chunk).await.unwrap();assert!(n>0);bytes.extend_from_slice(&chunk[..n]);
            if let Some((ClientFrame::Input(input),_))=ClientFrame::decode(&bytes).unwrap() {return serde_json::from_slice(&input).unwrap();}
        }
    }
    #[tokio::test]
    async fn claude_send_rechecks_panel_quota_before_reserving_request_id() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let id = SessionId::from_raw("quota");
        let path = setup(root, &id);
        let socket = root.join("host.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let cache = HistoryCache::default();
        let lock = tokio::sync::Mutex::new(());
        append(&path, json!({"seq":2,"type":"session_started","agent":"claude","capabilities":["session_control_v1"]}));
        let time = texo_proto::now_millis()/1000;
        let sample = |seq, checked, used| append(&path, json!({"seq":seq,"type":"rate_limit",
            "replace":true,"checked_at":checked,"windows":[
                {"id":"five_hour","utilization":0.06,"resets_at":time+1000},
                {"id":"seven_day","utilization":0.28,"resets_at":time+2000},
                {"id":"seven_day_model_Fable","utilization":used,"resets_at":time+2000}]}));
        let send = || run(root,&id,Some(&socket),&cache,&lock,
            Action::Send{request_id:"same".into(),text:"task".into(),allow_quota_override:false});
        sample(3,time-301,0.05);
        assert!(send().await.unwrap_err().to_string().contains("claude_quota_stale"));
        sample(4,time,0.60);
        assert!(send().await.unwrap_err().to_string().contains("claude_quota_stop_line"));
        sample(5,time,0.59);
        let host = async {
            let msg = next_input(&listener).await;
            assert_eq!(msg["request_id"],"same");
            append(&path,json!({"type":"user_message","seq":6,"request_id":"same","text":"task"}));
        };
        let (result,()) = tokio::join!(send(), host);
        assert_eq!(result.unwrap()["accepted"],true);
    }

    #[tokio::test]
    async fn claude_send_with_quota_override_delivers_past_stop_line_and_stale_snapshot() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let id = SessionId::from_raw("quota-override");
        let path = setup(root, &id);
        let socket = root.join("host.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let cache = HistoryCache::default();
        let lock = tokio::sync::Mutex::new(());
        append(&path, json!({
            "seq": 2,
            "type": "session_started",
            "agent": "claude",
            "capabilities": ["session_control_v1", "session_wake_v1"]
        }));
        let time = texo_proto::now_millis() / 1000;
        let sample = |seq, checked, used| append(&path, json!({
            "seq": seq,
            "type": "rate_limit",
            "replace": true,
            "checked_at": checked,
            "windows": [
                {"id": "five_hour", "utilization": 0.09, "resets_at": time + 1000},
                {"id": "seven_day", "utilization": used, "resets_at": time + 2000}
            ]
        }));

        // Stale snapshot still blocks default sends, but explicit override proceeds.
        sample(3, time - 301, 0.20);
        assert!(
            run(root, &id, Some(&socket), &cache, &lock, Action::Send {
                request_id: "default-stale".into(),
                text: "task".into(),
                allow_quota_override: false,
            }).await.unwrap_err().to_string().contains("claude_quota_stale")
        );

        sample(4, time, 0.88);
        assert!(
            run(root, &id, Some(&socket), &cache, &lock, Action::Send {
                request_id: "default-high".into(),
                text: "task".into(),
                allow_quota_override: false,
            }).await.unwrap_err().to_string().contains("claude_quota_stop_line")
        );

        let override_send = run(root, &id, Some(&socket), &cache, &lock, Action::Send {
            request_id: "override-req".into(),
            text: "authorized task".into(),
            allow_quota_override: true,
        });
        let host = async {
            let msg = next_input(&listener).await;
            assert_eq!(msg["request_id"], "override-req");
            assert_eq!(msg["text"], "authorized task");
            append(&path, json!({"type": "user_message", "seq": 5, "request_id": "override-req", "text": "authorized task"}));
            append(&path, json!({"type": "turn_completed", "seq": 6}));
        };
        let (result, ()) = tokio::join!(override_send, host);
        assert_eq!(result.unwrap()["accepted"], true);

        // Unattended Wake remains gated even after an authorized manual send.
        let wake_result = run(root, &id, Some(&socket), &cache, &lock, Action::Wake {
            request_id: "wake-blocked".into(),
            text: "continue".into(),
            after_sequence: 6,
        }).await.unwrap();
        assert_eq!(wake_result["accepted"], false);
        assert_eq!(wake_result["status"], "deferred");
        assert_eq!(wake_result["reason"], "claude_quota_stop_line");
    }

    #[tokio::test]
    async fn claude_send_with_model_and_quota_override_delivers_past_stop_line() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let id = SessionId::from_raw("quota-model-override");
        let path = setup(root, &id);
        let socket = root.join("host.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let cache = HistoryCache::default();
        let lock = tokio::sync::Mutex::new(());
        append(&path, json!({
            "seq": 2,
            "type": "session_started",
            "agent": "claude",
            "capabilities": ["session_control_v1", texo_proto::agent_session::MODEL_CONTROL_FEATURE]
        }));
        let time = texo_proto::now_millis() / 1000;
        append(&path, json!({
            "seq": 3,
            "type": "rate_limit",
            "replace": true,
            "checked_at": time,
            "windows": [
                {"id": "five_hour", "utilization": 0.09, "resets_at": time + 1000},
                {"id": "seven_day", "utilization": 0.88, "resets_at": time + 2000}
            ]
        }));
        let action = Action::SendWithModel {
            request_id: "override-model-req".into(),
            text: "authorized model task".into(),
            require_model: texo_proto::agent_session::RequiredModel {
                model: "claude-opus".into(),
                effort: "high".into(),
            },
            allow_quota_override: true,
        };
        let host = async {
            let msg = next_input(&listener).await;
            assert_eq!(msg["type"], "prompt_with_model");
            assert_eq!(msg["request_id"], "override-model-req");
            assert_eq!(msg["require_model"]["model"], "claude-opus");
            append(&path, json!({"type": "user_message", "seq": 4, "request_id": "override-model-req", "text": "authorized model task"}));
        };
        let (result, ()) = tokio::join!(run(root, &id, Some(&socket), &cache, &lock, action), host);
        assert_eq!(result.unwrap()["accepted"], true);
    }

    #[tokio::test]
    async fn session_permission_mode_is_session_scoped_confirmed_and_errors_are_named() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let id = SessionId::from_raw("permission-mode");
        let path = setup(root, &id);
        let socket = root.join("host.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let cache = HistoryCache::default();
        let lock = tokio::sync::Mutex::new(());
        append(&path, json!({"seq":2,"type":"session_started","agent":"codex",
            "capabilities":["session_control_v1","permission_mode","permission_mode_next_turn"]}));
        append(&path, json!({"seq":3,"type":"permission_mode_selected","mode":"auto"}));
        assert_eq!(cache.task(&path, None).unwrap()["permission_mode_current"], "auto");

        let select = run(root, &id, Some(&socket), &cache, &lock,
            Action::SelectPermissionMode { mode: "full-access".into() });
        let runtime = async {
            let msg = next_input(&listener).await;
            assert_eq!(msg["type"], "select_permission_mode");
            assert_eq!(msg["mode"], "full-access");
            // Scripted selection never becomes the Agent-wide remembered default.
            assert_eq!(msg["remember"], false);
            append(&path, json!({"seq":4,"type":"permission_mode_selected","mode":"full-access"}));
        };
        let (result, ()) = tokio::join!(select, runtime);
        let result = result.unwrap();
        assert_eq!(result["configured"], true);
        assert_eq!(result["permission_mode"], "full-access");
        assert_eq!(cache.task(&path, None).unwrap()["permission_mode_current"], "full-access");

        let rejected = run(root, &id, Some(&socket), &cache, &lock,
            Action::SelectPermissionMode { mode: "yolo".into() });
        let runtime = async {
            let msg = next_input(&listener).await;
            assert_eq!(msg["mode"], "yolo");
            append(&path, json!({"seq":5,"type":"permission_mode_error","message":"Permission tier yolo does not exist"}));
        };
        let (rejected, ()) = tokio::join!(rejected, runtime);
        let error = rejected.unwrap_err().to_string();
        assert!(error.contains("Failed to set permission mode") && error.contains("yolo"), "{error}");
        assert_eq!(cache.task(&path, None).unwrap()["permission_mode_current"], "full-access");
    }

    #[tokio::test]
    async fn subscription_confirmation_in_code_allows_task_and_wake_without_remote_check() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let id = SessionId::from_raw("consent");
        let path = setup(root, &id);
        let socket = root.join("unused.sock");
        let cache = HistoryCache::default();
        let lock = tokio::sync::Mutex::new(());
        for (seq, agent, provider) in [(2, "antigravity", "google"), (5, "texo-agent", "kimi-code")] {
            append(&path, json!({"seq":seq, "type":"session_started","agent":agent,"capabilities":["session_control_v1","team_message_v1"]}));
            append(&path, json!({"seq":seq+1, "type":"configuration_applied","provider":provider}));
            let action = Action::Send {request_id:format!("a{seq}"), text:"task".into(), allow_quota_override:false};
            let send_result = run(root, &id, Some(&socket), &cache, &lock, action).await.unwrap();
            assert_eq!(send_result["status"], "unknown");
            let action = Action::TeamMessage {request_id:format!("b{seq}"), text:"wake".into(), after_sequence:seq+1};
            let wake_result = run(root, &id, Some(&socket), &cache, &lock, action).await.unwrap();
            assert_ne!(wake_result["reason"], automation_risk::REASON);
        }
    }
    #[tokio::test]
    async fn model_control_waits_for_its_own_receipt_and_isolates_runtime_generations() {
        let root = tempfile::tempdir().unwrap();
        let session = SessionId::from_raw("model");
        let path = setup(root.path(), &session);
        let cache = HistoryCache::default();
        let socket = root.path().join("host.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let run = |action| super::model_control(root.path(), &session, Some(&socket), Some("host1"), &cache, action);
        assert_eq!(run(Action::ReadModel).await.unwrap()["status"], "unsupported");
        let start = |seq,generation| json!({
            "type":"session_started","seq":seq,"agent":"codex","journal_generation":generation,
            "capabilities":["session_control_v1",texo_proto::agent_session::MODEL_CONTROL_FEATURE]
        });
        append(&path, start(2, "host1"));
        append(&path, json!({"type":"model_catalog","seq":3,"models":[{"id":"sol","efforts":["high","xhigh"]}]}));
        append(&path, json!({"type":"model_selected","seq":4,"model":"sol","effort":"high"}));
        append(&path, json!({"type":"turn_started","seq":5,"selection":{"model":"sol","effort":"high"}}));
        let runtime = async {
            let input = next_input(&listener).await;
            assert_eq!(input["type"], "select_model_exact");
            assert_eq!(input["journal_generation"], "host1");
            assert_eq!(input["effort"], "xhigh");
            append(&path, json!({"type":"model_selection_receipt","seq":6,
                "operation_id":"another-client","status":"unsupported"}));
            append(&path, json!({"type":"model_selected","seq":7,"model":"sol","effort":"xhigh"}));
            append(&path, json!({"type":"model_selection_receipt","seq":8,
                "operation_id":input["operation_id"],"status":"applied","selection":{"model":"sol","effort":"xhigh"}}));
        };
        let (result, ()) = tokio::join!(run(Action::SetModel {model:None,effort:Some("xhigh".into())}), runtime);
        let result = result.unwrap();
        assert_eq!(result["status"], "applied");
        assert_eq!(result["effective"]["effort"], "high");
        assert_eq!(result["effective"]["active"], true);
        assert_eq!(result["next_turn"]["effort"], "xhigh");
        let read_new_host = || super::model_control(root.path(), &session, Some(&socket), Some("host2"), &cache, Action::ReadModel);
        let starting = read_new_host().await.unwrap();
        assert_eq!(starting["status"], "unconfirmed");
        assert!(starting["next_turn"].is_null());
        assert!(starting["catalog"].is_null());
        append(&path, start(9, "host2"));
        let restarted = read_new_host().await.unwrap();
        assert_eq!(restarted["status"], "unconfirmed");
        assert_eq!(restarted["effective"]["active"], false);
        assert!(restarted["next_turn"].is_null());
        assert!(restarted["catalog"].is_null());
    }

    #[tokio::test]
    async fn rejected_model_guard_is_queryable_without_replaying_the_prompt() {
        let root = tempfile::tempdir().unwrap();
        let session = SessionId::from_raw("guard");
        let path = setup(root.path(), &session);
        append(&path, json!({"type":"session_started","seq":2,"capabilities":[
            "session_control_v1",texo_proto::agent_session::MODEL_CONTROL_FEATURE]}));
        let cache = HistoryCache::default();
        let lock = tokio::sync::Mutex::new(());
        let socket = root.path().join("host.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let run = |action| super::run(root.path(), &session, Some(&socket), &cache, &lock, action);
        let action = Action::SendWithModel {
            request_id:"first".into(),text:"test".into(),
            require_model:texo_proto::agent_session::RequiredModel {model:"sol".into(),effort:"xhigh".into()},
            allow_quota_override:false,
        };
        let runtime = async {
            let input = next_input(&listener).await;
            assert_eq!(input["type"], "prompt_with_model");
            assert_eq!(input["require_model"]["effort"], "xhigh");
            append(&path, json!({"type":"prompt_rejected","seq":3,"request_id":"first",
                "reason":"model_selection_changed"}));
        };
        let (sent, ()) = tokio::join!(run(action.clone()), runtime);
        assert_eq!(sent.unwrap()["status"], "rejected");
        assert_eq!(run(action).await.unwrap()["status"], "rejected");
        let read = run(Action::Read {request_id:Some("first".into())}).await.unwrap();
        assert_eq!(read["status"], "rejected");
        assert_eq!(read["prompt"], "test");
        assert_eq!(run(Action::Read {request_id:None}).await.unwrap()["status"], "not_received");
    }

    fn idle_wake_parent(root:&Path,id:&SessionId)->std::path::PathBuf {
        let path=setup(root,id);
        append(&path,json!({"type":"session_started","seq":2,"capabilities":["session_control_v1","session_wake_v1"]}));
        append(&path,json!({"type":"user_message","seq":3,"text":"goal"}));
        append(&path,json!({"type":"turn_completed","seq":4}));path
    }
    #[tokio::test]
    async fn uncertain_wake_is_never_replayed_after_gateway_restart() {
        let dir=tempfile::tempdir().unwrap();let id=SessionId::from_raw("abc234");let path=idle_wake_parent(dir.path(),&id);
        let socket=dir.path().join("host.sock");let listener=UnixListener::bind(&socket).unwrap();
        let worker=tokio::spawn(async move {
            let message=next_input(&listener).await;assert_eq!(message["type"],"session_wake");
            append(&path,json!({"type":"wake_unknown","seq":5,"request_id":message["request_id"]}));
            assert!(tokio::time::timeout(Duration::from_millis(300),listener.accept()).await.is_err());
        });
        let action=||Action::Wake{request_id:"wake-once".into(),text:"notification".into(),after_sequence:4};
        let cache=HistoryCache::default();let lock=tokio::sync::Mutex::new(());
        assert_eq!(run(dir.path(),&id,Some(&socket),&cache,&lock,action()).await.unwrap()["status"],"unknown");
        let cache=HistoryCache::default();let lock=tokio::sync::Mutex::new(());
        assert_eq!(run(dir.path(),&id,Some(&socket),&cache,&lock,action()).await.unwrap()["status"],"unknown");
        assert_eq!(run(dir.path(),&id,None,&cache,&lock,Action::Read{request_id:Some("wake-once".into())}).await.unwrap()["status"],"unknown");
        worker.await.unwrap();
    }
    #[tokio::test]
    async fn confirmed_wake_deferral_can_retry_after_a_new_cursor() {
        let dir=tempfile::tempdir().unwrap();let id=SessionId::from_raw("abc234");let path=idle_wake_parent(dir.path(),&id);
        let socket=dir.path().join("host.sock");let listener=UnixListener::bind(&socket).unwrap();
        let worker=tokio::spawn(async move {
            let first=next_input(&listener).await;
            append(&path,json!({"type":"wake_deferred","seq":5,"request_id":first["request_id"],"reason":"state_changed"}));
            let second=next_input(&listener).await;assert_eq!(first["request_id"],second["request_id"]);assert_eq!(second["after_sequence"],5);
            append(&path,json!({"type":"user_message","seq":6,"request_id":second["request_id"],"text":second["text"],"origin":"texo_supervision"}));
            append(&path,json!({"type":"turn_completed","seq":7}));
        });
        let action=|after_sequence|Action::Wake{request_id:"wake-deferral".into(),text:"notification".into(),after_sequence};
        let cache=HistoryCache::default();let lock=tokio::sync::Mutex::new(());
        // A stale Core snapshot does not send bytes at all.
        assert_eq!(run(dir.path(),&id,Some(&socket),&cache,&lock,action(3)).await.unwrap()["status"],"deferred");
        assert_eq!(run(dir.path(),&id,Some(&socket),&cache,&lock,action(4)).await.unwrap()["status"],"deferred");
        assert_eq!(run(dir.path(),&id,Some(&socket),&cache,&lock,action(5)).await.unwrap()["accepted"],true);
        worker.await.unwrap();
    }
    #[tokio::test]
    async fn concurrent_duplicate_delivery_executes_once_and_keeps_its_result() {
        let dir = tempfile::tempdir().unwrap();
        let id = SessionId::from_raw("abc234");
        let path = setup(dir.path(), &id);
        let socket = dir.path().join("host.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let worker = tokio::spawn(async move {
            let (mut stream, _) = listener.accept().await.unwrap();
            let mut bytes = Vec::new();
            let mut chunk = [0u8; 1024];
            loop {
                let count = stream.read(&mut chunk).await.unwrap();
                assert!(count > 0);
                bytes.extend_from_slice(&chunk[..count]);
                if let Some((ClientFrame::Input(input), _)) = ClientFrame::decode(&bytes).unwrap() {
                    let message: Value = serde_json::from_slice(&input).unwrap();
                    append(
                        &path,
                        json!({"type":"user_message","seq":2,"text":message["text"],"request_id":message["request_id"]}),
                    );
                    append(&path, json!({"type":"turn_started","seq":3}));
                    append(
                        &path,
                        json!({"type":"assistant_message","seq":4,"text":"result"}),
                    );
                    append(&path, json!({"type":"turn_completed","seq":5}));
                    break;
                }
            }
            assert!(
                tokio::time::timeout(Duration::from_millis(300), listener.accept())
                    .await
                    .is_err(),
                "duplicate input opened a second delivery"
            );
        });
        let cache = HistoryCache::default();
        let lock = tokio::sync::Mutex::new(());
        let action = || Action::Send {
            request_id: "same-task".into(),
            text: "work".into(),
            allow_quota_override: false,
        };
        let (one, two) = tokio::join!(
            run(dir.path(), &id, Some(&socket), &cache, &lock, action()),
            run(dir.path(), &id, Some(&socket), &cache, &lock, action())
        );
        for result in [one.unwrap(), two.unwrap()] {
            assert_eq!(result["accepted"], true);
            assert_eq!(result["answer"], "result");
            assert_eq!(result["verified"], false);
        }
        assert!(
            run(
                dir.path(),
                &id,
                Some(&socket),
                &cache,
                &lock,
                Action::Send {
                    request_id: "same-task".into(),
                    text: "different".into(),
                    allow_quota_override: false
                }
            )
            .await
            .is_err()
        );
        worker.await.unwrap();
    }
    #[tokio::test]
    async fn unconfigured_runtime_cannot_reserve_or_receive_a_task() {
        let dir = tempfile::tempdir().unwrap();
        let id = SessionId::from_raw("abc234");
        let path = setup(dir.path(), &id);
        append(&path, json!({"type":"configuration_required","seq":2}));
        let error = run(
            dir.path(),
            &id,
            Some(&dir.path().join("unused.sock")),
            &HistoryCache::default(),
            &tokio::sync::Mutex::new(()),
            Action::Send {
                request_id: "task".into(),
                text: "work".into(),
                allow_quota_override: false,
            },
        )
        .await
        .unwrap_err();
        assert!(error.to_string().contains("no model configured"));
        assert!(!dir.path().join("agent-requests.sqlite3").exists());
    }

    #[tokio::test]
    async fn reserved_delivery_survives_restart_as_unknown_without_replay() {
        let dir = tempfile::tempdir().unwrap();
        let id = SessionId::from_raw("abc234");
        setup(dir.path(), &id);
        let mut db = receipts(dir.path()).unwrap();
        db.transaction(|tx| {
            texo_storage::put(
                tx,
                "requests",
                "abc234:uncertain",
                br#"{"text":"work","after":1}"#,
                0,
            )
        })
        .unwrap();
        drop(db);
        let socket = dir.path().join("unused.sock");
        let listener = UnixListener::bind(&socket).unwrap();
        let result = run(
            dir.path(),
            &id,
            Some(&socket),
            &HistoryCache::default(),
            &tokio::sync::Mutex::new(()),
            Action::Send {
                request_id: "uncertain".into(),
                text: "work".into(),
                allow_quota_override: false,
            },
        )
        .await
        .unwrap();
        assert_eq!(result["status"], "unknown");
        let read = run(
            dir.path(), &id, None, &HistoryCache::default(),
            &tokio::sync::Mutex::new(()), Action::Read { request_id: Some("uncertain".into()) },
        ).await.unwrap();
        assert_eq!(read["status"], "unknown");
        assert_eq!(read["prompt"], "work");
        assert!(
            tokio::time::timeout(Duration::from_millis(100), listener.accept())
                .await
                .is_err()
        );
    }
}

#[cfg(test)]
mod cooperative_exit_tests {
    use super::*;
    use tokio::{net::UnixListener,io::AsyncReadExt};
    fn append(path:&Path,event:Value){use std::io::Write;writeln!(std::fs::OpenOptions::new().create(true).append(true).open(path).unwrap(),"{event}").unwrap();}
    #[tokio::test]
    async fn graceful_exit_requires_runtime_receipt_and_retries_never_send_twice(){
        let root=tempfile::Builder::new().prefix("ce.").tempdir_in("/tmp").unwrap();let id=SessionId::from_raw("child1");let path=root.path().join("agents/child1/events.jsonl");std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        append(&path,json!({"seq":1,"type":"session_started","capabilities":["team_exit_v1"]}));append(&path,json!({"seq":2,"type":"user_message","text":"goal"}));append(&path,json!({"seq":3,"type":"turn_completed"}));
        let socket=root.path().join("host.sock");let listener=UnixListener::bind(&socket).unwrap();let journal=path.clone();
        let host=tokio::spawn(async move {let (mut stream,_)=listener.accept().await.unwrap();let mut bytes=vec![];let mut chunk=[0;4096];let message=loop{let n=stream.read(&mut chunk).await.unwrap();assert!(n>0);bytes.extend_from_slice(&chunk[..n]);if let Some((ClientFrame::Input(data),_))=ClientFrame::decode(&bytes).unwrap(){break serde_json::from_slice::<Value>(&data).unwrap();}};assert_eq!(message["type"],"team_exit");append(&journal,json!({"seq":4,"type":"team_exited","request_id":message["request_id"]}));assert!(tokio::time::timeout(Duration::from_millis(150),listener.accept()).await.is_err());});
        let action=||Action::TeamExit{request_id:"exit-once".into(),after_sequence:3};let cache=HistoryCache::default();let lock=tokio::sync::Mutex::new(());
        assert_eq!(run(root.path(),&id,Some(&socket),&cache,&lock,action()).await.unwrap()["status"],"exited");
        assert_eq!(run(root.path(),&id,None,&HistoryCache::default(),&lock,action()).await.unwrap()["status"],"exited");host.await.unwrap();
    }
}
