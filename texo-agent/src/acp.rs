//! ACP v1 editor adapter. Each session is a real texo agent runtime, not a second agent loop.
use crate::{
    config::{Config, McpConfig},
    protocol::{Mode, id},
    provider::Provider,
    tools::ProcessGroup,
};
use anyhow::{Context, Result, bail};
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, HashSet},
    io::Write,
    os::unix::{fs::OpenOptionsExt, process::CommandExt},
    path::{Path, PathBuf},
    process::Stdio,
};
use tokio::{
    io::{AsyncWriteExt, BufReader},
    process::{Child, ChildStdin},
    sync::mpsc,
};

struct Session {
    generation: u128,
    child: Child,
    _group: ProcessGroup,
    input: ChildStdin,
    setup: Option<(Value, bool)>,
    prompt: Option<Value>,
    setting: Option<(Value, String)>,
    mode: Mode,
    baseline: u64,
    streamed: HashSet<String>,
}
impl Drop for Session {
    fn drop(&mut self) {
        let _ = self.child.start_kill();
    }
}
fn send(value: Value) -> Result<()> {
    let mut out = std::io::stdout().lock();
    writeln!(out, "{value}")?;
    out.flush()?;
    Ok(())
}
fn ok(id: Value, result: Value) -> Result<()> {
    send(json!({"jsonrpc":"2.0","id":id,"result":result}))
}
fn error(id: Value, code: i64, message: &str) -> Result<()> {
    send(json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":message}}))
}
fn update(session: &str, value: Value) -> Result<()> {
    send(
        json!({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":session,"update":value}}),
    )
}
fn translate(session: &str, event: &Value, streamed: &mut HashSet<String>) -> Result<()> {
    let text = event["text"].as_str().unwrap_or("");
    let item = event["item"].as_str().unwrap_or("");
    match event["type"].as_str() {
        Some("user_message") => update(
            session,
            json!({"sessionUpdate":"user_message_chunk","content":{"type":"text","text":text}}),
        ),
        Some("assistant_delta") => {
            streamed.insert(item.into());
            update(
                session,
                json!({"sessionUpdate":"agent_message_chunk","messageId":item,"content":{"type":"text","text":text}}),
            )
        }
        Some("assistant_message") if !streamed.contains(item) => update(
            session,
            json!({"sessionUpdate":"agent_message_chunk","messageId":item,"content":{"type":"text","text":text}}),
        ),
        Some("tool_requested") => update(
            session,
            json!({"sessionUpdate":"tool_call","toolCallId":event["call_id"],"title":event["name"],"kind":"other","status":"pending","rawInput":event["arguments"]}),
        ),
        Some("tool_started") => update(
            session,
            json!({"sessionUpdate":"tool_call_update","toolCallId":event["call_id"],"status":"in_progress"}),
        ),
        Some("tool_completed") => update(
            session,
            json!({"sessionUpdate":"tool_call_update","toolCallId":event["call_id"],"status":if event["success"]==true{"completed"}else{"failed"},"content":[{"type":"content","content":{"type":"text","text":event["output"].as_str().unwrap_or("")}}]}),
        ),
        Some("permission_mode_selected") => update(
            session,
            json!({"sessionUpdate":"current_mode_update","currentModeId":event["mode"]}),
        ),
        Some("notice") => update(
            session,
            json!({"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":event["message"].as_str().unwrap_or("")}}),
        ),
        Some("plan_updated") => update(
            session,
            json!({"sessionUpdate":"plan","entries":event["steps"].as_array().map(|steps| steps.iter().map(|step| json!({"content":step["step"],"status":step["status"],"priority":"medium"})).collect::<Vec<_>>()).unwrap_or_default()}),
        ),
        _ => Ok(()),
    }
}
async fn input(session: &mut Session, value: Value) -> Result<()> {
    session
        .input
        .write_all(format!("{value}\n").as_bytes())
        .await?;
    session.input.flush().await?;
    Ok(())
}
fn session_id(value: &Value) -> Result<&str> {
    let value = value.as_str().context("Missing sessionId")?;
    if value.is_empty()
        || value.len() > 128
        || !value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    {
        bail!("Invalid sessionId");
    }
    Ok(value)
}
fn prompt(parts: &Value) -> Result<Value> {
    let mut text = vec![];
    let mut images = vec![];
    let mut files = vec![];
    for item in parts.as_array().context("prompt must be content blocks")? {
        match item["type"].as_str() {
            Some("text") => text.push(item["text"].as_str().context("Missing text")?.to_owned()),
            Some("image") => {
                images.push(json!({"name":"image","mime":item["mimeType"],"base64":item["data"]}))
            }
            Some("resource") => {
                let resource = &item["resource"];
                let name = resource["uri"]
                    .as_str()
                    .unwrap_or("attachment")
                    .rsplit('/')
                    .next()
                    .unwrap_or("attachment");
                let data = if let Some(text) = resource["text"].as_str() {
                    STANDARD.encode(text)
                } else {
                    resource["blob"]
                        .as_str()
                        .context("Embedded resource requires text or blob")?
                        .to_owned()
                };
                files.push(json!({"name":name,"mime":resource["mimeType"].as_str().unwrap_or("text/plain"),"base64":data}));
            }
            _ => bail!("Unsupported ACP content block"),
        }
    }
    Ok(json!({"type":"prompt","text":text.join("\n"),"images":images,"files":files}))
}
async fn start(
    home: &Path,
    config: &Config,
    params: &Value,
    session: &str,
    request: Value,
    new: bool,
    events: mpsc::Sender<(String, u128, Value)>,
) -> Result<Session> {
    let cwd = PathBuf::from(params["cwd"].as_str().context("Missing absolute cwd")?);
    if !cwd.is_absolute() {
        bail!("ACP cwd must be absolute");
    }
    let cwd = cwd.canonicalize()?;
    let dir = home.join(session);
    if !new && !dir.join("texo-agent-state.json").is_file() {
        bail!("Session does not exist");
    }
    let mut configured = config.clone();
    for server in params["mcpServers"]
        .as_array()
        .context("mcpServers must be an array")?
    {
        let name = server["name"].as_str().context("Missing MCP name")?;
        let mut entry = McpConfig::default();
        match server["type"].as_str() {
            None | Some("stdio") => {
                entry.command = server["command"]
                    .as_str()
                    .context("Missing MCP command")?
                    .into();
                entry.args = serde_json::from_value(server["args"].clone())?;
                for env in server["env"].as_array().context("Missing MCP env array")? {
                    entry.env.insert(
                        env["name"].as_str().context("Missing env name")?.into(),
                        env["value"].as_str().context("Missing env value")?.into(),
                    );
                }
            }
            Some("http") => {
                entry.url = Some(server["url"].as_str().context("Missing MCP URL")?.into());
                for header in server["headers"]
                    .as_array()
                    .context("Missing HTTP headers")?
                {
                    let name = header["name"].as_str().context("Invalid header")?;
                    let value = header["value"].as_str().context("Invalid header value")?;
                    entry.headers.insert(name.into(), value.into());
                }
            }
            _ => bail!("Unsupported MCP transport"),
        }
        configured.mcp_servers.insert(name.into(), entry);
    }
    std::fs::create_dir_all(&dir)?;
    let path = dir.join("acp-config.json");
    let mut file = std::fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(&path)?;
    file.write_all(&serde_json::to_vec(&configured)?)?;
    file.sync_all()?;
    let mut streamed = HashSet::new();
    let mut baseline = 0;
    if dir.join("events.jsonl").exists() {
        use std::io::BufRead;
        for line in std::io::BufReader::new(std::fs::File::open(dir.join("events.jsonl"))?).lines()
        {
            let event: Value = serde_json::from_str(&line?)?;
            baseline = event["seq"]
                .as_u64()
                .context("Invalid saved event sequence")?;
            if !new {
                translate(session, &event, &mut streamed)?;
                if event["type"] == "user_message" {
                    for reference in event["images"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .chain(event["files"].as_array().into_iter().flatten())
                    {
                        let key = reference["id"].as_str().context("Missing attachment ID")?;
                        if key.contains('/') || !key.starts_with("attachment-") {
                            bail!("Invalid saved attachment reference");
                        }
                        let bytes = std::fs::read(dir.join("attachments").join(key))?;
                        let mime = reference["mime"]
                            .as_str()
                            .unwrap_or("application/octet-stream");
                        let content = if mime.starts_with("image/") {
                            json!({"type":"image","mimeType":mime,"data":STANDARD.encode(bytes)})
                        } else {
                            let mut resource = json!({"uri":format!("texo-attachment://{session}/{key}"),"mimeType":mime});
                            if let Ok(text) = std::str::from_utf8(&bytes)
                                && mime != "application/pdf"
                            {
                                resource["text"] = text.into();
                            } else {
                                resource["blob"] = STANDARD.encode(bytes).into();
                            }
                            json!({"type":"resource","resource":resource})
                        };
                        update(
                            session,
                            json!({"sessionUpdate":"user_message_chunk","content":content}),
                        )?;
                    }
                }
            }
        }
    }
    let mut command = tokio::process::Command::new(std::env::current_exe()?);
    command
        .arg("--stdio")
        .arg("--config")
        .arg(&path)
        .arg("--home")
        .arg(home)
        .arg("--session")
        .arg(session)
        .arg("--cwd")
        .arg(cwd)
        .env("TEXO_AGENT_NO_QUESTION", "1")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    if config.pinned && let Some(a) = &config.account { command.arg("--profile-id").arg(&a.profile_id); }
    command.as_std_mut().process_group(0);
    for name in [
        "TEXO_AGENT_PROVIDER",
        "TEXO_AGENT_PROFILE_ID",
        "TEXO_AGENT_API_KEY",
        "TEXO_AGENT_MODEL",
        "TEXO_AGENT_BASE_URL",
        "TEXO_AGENT_HOME",
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "OPENCODE_API_KEY",
    ] {
        command.env_remove(name);
    }
    let mut child = command.spawn()?;
    let group = ProcessGroup(child.id().context("No ACP runtime PID")?);
    let mut reader = BufReader::new(child.stdout.take().unwrap());
    let sender = events;
    let key = session.to_owned();
    let generation = rand::random::<u128>();
    tokio::spawn(async move {
        while let Ok(Some(line)) = crate::mcp::line(&mut reader, 18 * 1024 * 1024).await {
            let Ok(event) = serde_json::from_str(&line) else {
                break;
            };
            if sender.send((key.clone(), generation, event)).await.is_err() {
                break;
            }
        }
        let _ = sender
            .send((key, generation, json!({"type":"_exit"})))
            .await;
    });
    Ok(Session {
        generation,
        input: child.stdin.take().unwrap(),
        child,
        _group: group,
        setup: Some((request, new)),
        prompt: None,
        setting: None,
        mode: Mode::default(),
        baseline,
        streamed,
    })
}
pub async fn run(home: PathBuf, mut config: Config, provider: Option<Provider>) -> Result<()> {
    if let Some(provider) = provider {
        config.api_key = Some(provider.key);
        config.base_url = Some(provider.base_url);
        config.model = Some(provider.model);
        config.reasoning_effort = provider.reasoning_effort;
        config.model_efforts = provider.effort_catalog;
        config.model_protocols = provider.protocol_catalog.iter().filter_map(|(id, kind)| kind.map(|kind| (id.clone(), kind))).collect();
        config.model_protocols.extend(provider.model_protocols.clone());
        config.model_contexts = provider.context_catalog;
        config.model_contexts.extend(provider.context_overrides);
        config.provider = provider.kind;
    }
    let (tx, mut events) = mpsc::channel(128);
    let (requests, mut inbox) = mpsc::channel(32);
    tokio::spawn(async move {
        let mut reader = BufReader::new(tokio::io::stdin());
        loop {
            match crate::mcp::line(&mut reader, 18 * 1024 * 1024).await {
                Ok(Some(line)) => {
                    if requests
                        .send(serde_json::from_str::<Value>(&line).map_err(anyhow::Error::from))
                        .await
                        .is_err()
                    {
                        break;
                    }
                }
                Ok(None) => break,
                Err(e) => {
                    let _ = requests.send(Err(e)).await;
                    break;
                }
            }
        }
    });
    let mut initialized = false;
    let mut sessions: BTreeMap<String, Session> = BTreeMap::new();
    let mut permissions: BTreeMap<String, (String, String)> = BTreeMap::new();
    loop {
        tokio::select! {
            item=inbox.recv()=>{
                let Some(item)=item else {break;};
                let request=match item {Ok(value)=>value,Err(_)=>{error(Value::Null,-32700,"Invalid JSON-RPC input")?;continue;}};
                let request_id=request.get("id").cloned();
                if request["jsonrpc"]!="2.0" {error(request_id.unwrap_or(Value::Null),-32600,"Invalid JSON-RPC version")?;continue;}
                if request.get("method").is_none() {
                    if let Some(id)=request["id"].as_str() && let Some((sid,approval))=permissions.remove(id) && let Some(session)=sessions.get_mut(&sid) {
                        let selected=&request["result"]["outcome"];
                        let decision=if selected["outcome"]=="selected" {match selected["optionId"].as_str(){Some("allow_once")=>"allow_once",Some("allow_session")=>"allow_session",_=>"deny"}}else{"deny"};
                        input(session,json!({"type":"approval","approval_id":approval,"decision":decision})).await?;
                    }
                    continue;
                }
                let method=request["method"].as_str().unwrap_or("");let params=&request["params"];
                let action=async {
                    if method=="initialize" {
                        if params["protocolVersion"]!=1 {bail!("Only ACP protocolVersion 1 is supported");}
                        initialized=true;
                        ok(request_id.clone().context("initialize requires id")?,json!({"protocolVersion":1,"agentInfo":{"name":"texo-agent","title":"texo agent","version":env!("CARGO_PKG_VERSION")},"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true,"embeddedContext":true},"mcpCapabilities":{"http":true,"sse":false},"sessionCapabilities":{"close":{}}},"authMethods":[]}))?;return Ok(());
                    }
                    if !initialized {bail!("Initialize the ACP connection first");}
                    if matches!(method,"session/new"|"session/load") {
                        if config.api_key.is_none() || config.model.is_none(){error(request_id.clone().unwrap_or(Value::Null),-32000,"Configure texo agent model credentials before creating a session")?;return Ok(());}
                        if sessions.len()>=32 {bail!("At most 32 active ACP sessions");}
                        let sid=if method=="session/new"{id("acp")}else{session_id(&params["sessionId"])?.to_owned()};
                        if sessions.contains_key(&sid){bail!("Session is already active");}
                        let session=start(&home,&config,params,&sid,request_id.clone().context("Session setup requires request id")?,method=="session/new",tx.clone()).await?;
                        sessions.insert(sid,session);return Ok(());
                    }
                    let sid=session_id(&params["sessionId"])?;
                    let session=sessions.get_mut(sid).context("Unknown ACP session")?;
                    if session.setup.is_some() {bail!("Session is not ready");}
                    match method {
                        "session/prompt"=>{
                            if session.prompt.is_some() || session.setting.is_some(){bail!("Session is busy");}
                            let value=prompt(&params["prompt"])?;
                            session.prompt=Some(request_id.clone().context("Prompt requires request id")?);input(session,value).await?;
                        },
                        "session/cancel"=>{input(session,json!({"type":"cancel"})).await?;if let Some(id)=request_id.clone(){ok(id,json!({}))?;}},
                        "session/set_mode"|"session/set_model"=>{
                            if (method=="session/set_model" && session.prompt.is_some()) || session.setting.is_some(){bail!("Session is busy");}
                            let (value,expected)=if method=="session/set_mode"{(json!({"type":"select_permission_mode","mode":params["modeId"]}),"permission_mode_selected")}else{(json!({"type":"select_model","model":params["modelId"]}),"model_selected")};
                            session.setting=Some((request_id.clone().context("Setting requires id")?,expected.into()));input(session,value).await?;
                        },
                        "session/close"=>{
                            if let Some(prompt)=session.prompt.take(){ok(prompt,json!({"stopReason":"cancelled"}))?;}
                            session.child.kill().await?; session.child.wait().await?;
                            sessions.remove(sid);permissions.retain(|_,v|v.0!=sid);
                            ok(request_id.clone().context("Close requires id")?,json!({}))?;
                        },
                        _=>{if let Some(id)=request_id.clone(){error(id,-32601,"Unsupported ACP method")?;}},
                    }
                    Ok::<(),anyhow::Error>(())
                }.await;
                if let Err(err)=action && let Some(id)=request_id {error(id,-32602,&err.to_string())?;}
            },
            item=events.recv()=>{
                let Some((sid,generation,event))=item else {break;};let Some(session)=sessions.get_mut(&sid) else {continue;};
                if session.generation!=generation {continue;}
                if event["seq"].as_u64().is_some_and(|seq|seq<=session.baseline){continue;}
                translate(&sid,&event,&mut session.streamed)?;
                match event["type"].as_str() {
                    Some("permission_mode_selected")=>{session.mode=serde_json::from_value(event["mode"].clone())?;},
                    Some("approval_resolved")=>{permissions.retain(|_,v|v.0!=sid || event["approval_id"]!=v.1);},
                    Some("model_selection_error"|"permission_mode_error")=>{if let Some((request,_))=session.setting.take(){error(request,-32602,event["message"].as_str().unwrap_or("Invalid setting"))?;}},
                    Some("configuration_applied")=>{
                        if let Some((request,new))=session.setup.take(){let mut result=json!({"modes":{"currentModeId":session.mode,"availableModes":[{"id":"default","name":"Default"},{"id":"read-only","name":"Read only"},{"id":"plan","name":"Plan"},{"id":"accept-edits","name":"Accept edits"},{"id":"auto","name":"Auto"}]}});if new{result["sessionId"]=sid.clone().into();}ok(request,result)?;}
                    },
                    Some("configuration_required"|"configuration_error")=>{if let Some((request,_))=session.setup.take(){error(request,-32000,"Model credentials are required or invalid")?;}},
                    Some("approval_required")=>{
                        let request=id("permission");permissions.insert(request.clone(),(sid.clone(),event["approval_id"].as_str().context("Missing approval ID")?.into()));
                        send(json!({"jsonrpc":"2.0","id":request,"method":"session/request_permission","params":{"sessionId":sid,"toolCall":{"toolCallId":event["call_id"],"title":format!("{}: {}",event["name"].as_str().unwrap_or("tool"),event["summary"].as_str().unwrap_or("")),"status":"pending"},"options":[{"optionId":"allow_once","name":"Allow once","kind":"allow_once"},{"optionId":"allow_session","name":"Allow exact action for session","kind":"allow_always"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}}))?;
                    },
                    Some("turn_completed"|"turn_cancelled")=>{if let Some(request)=session.prompt.take(){ok(request,json!({"stopReason":if event["type"]=="turn_cancelled"{"cancelled"}else{"end_turn"}}))?;}permissions.retain(|_,v|v.0!=sid);},
                    Some("turn_failed"|"protocol_error")=>{
                        if let Some(request)=session.prompt.take(){error(request,-32603,event["message"].as_str().unwrap_or("Runtime failed"))?;}
                        if let Some((request,_))=session.setting.take(){error(request,-32602,event["message"].as_str().unwrap_or("Invalid setting"))?;}
                    },
                    Some("_exit")=>{
                        if let Some((request,_))=session.setup.take(){error(request,-32603,"Agent runtime exited during setup")?;}
                        if let Some(request)=session.prompt.take(){error(request,-32603,"Agent runtime exited")?;}
                        sessions.remove(&sid);permissions.retain(|_,v|v.0!=sid);
                    },
                    _=>{},
                }
                if let Some(session)=sessions.get_mut(&sid) && session.setting.as_ref().is_some_and(|(_,kind)|event["type"]==kind.as_str()) {let (request,_)=session.setting.take().unwrap();ok(request,json!({}))?;}
            }
        }
    }
    Ok(())
}
