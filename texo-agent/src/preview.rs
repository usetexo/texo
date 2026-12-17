//! Session-owned development servers. Reading a launch file never grants permission.
use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, VecDeque},
    net::{Ipv4Addr, TcpListener},
    path::{Path, PathBuf},
    process::Stdio,
    sync::{Arc, Mutex},
    time::Duration,
};
use tokio::{io::AsyncReadExt, process::Child};

#[derive(Clone, Default)]
pub struct Servers(Arc<tokio::sync::Mutex<BTreeMap<String, Instance>>>);
struct Instance {
    child: Child,
    group: Option<crate::tools::ProcessGroup>,
    _sandbox: crate::sandbox::Prepared,
    stdout: Arc<Mutex<VecDeque<u8>>>,
    stderr: Arc<Mutex<VecDeque<u8>>>,
    url: String,
    port: u16,
    auto_verify: bool,
    dirty: bool,
    ready: bool,
}
impl Drop for Instance {
    fn drop(&mut self) {
        self.group.take();
        let _ = self.child.start_kill();
    }
}
impl Instance {
    fn status(&mut self, name: &str) -> Result<Value> {
        let exit = self.child.try_wait()?;
        if exit.is_some() {
            self.group.take();
            self.ready = false;
        }
        Ok(
            json!({"name":name,"pid":self.child.id(),"running":exit.is_none(),"ready":self.ready,
            "exit_code":exit.and_then(|s|s.code()),"url":self.url,"port":self.port,
            "lifetime":"session_runtime; survives tool calls and turns, stops when runtime exits",
            "readiness_scope":"HTTP launch check only; inspect the actual application",
            "autoVerify":self.auto_verify,"needs_browser_check":self.auto_verify && self.dirty && self.ready}),
        )
    }
}
#[derive(Deserialize)]
struct LaunchFile {
    configurations: Vec<Value>,
    #[serde(default = "yes", rename = "autoVerify")]
    auto_verify: bool,
}
#[derive(Clone, Deserialize)]
struct Launch {
    name: String,
    #[serde(rename = "runtimeExecutable")]
    executable: String,
    #[serde(default, rename = "runtimeArgs")]
    runtime_args: Vec<String>,
    #[serde(default)]
    program: Option<String>,
    #[serde(default)]
    args: Vec<String>,
    #[serde(default)]
    cwd: Option<String>,
    port: u16,
    #[serde(default)]
    env: BTreeMap<String, String>,
    #[serde(default = "yes", rename = "autoPort")]
    auto_port: bool,
    #[serde(default, rename = "autoVerify")]
    auto_verify: Option<bool>,
    #[serde(default)]
    url: Option<String>,
}
fn yes() -> bool {
    true
}
fn configurations(root: &Path) -> Result<(PathBuf, String, LaunchFile)> {
    let name = if root.join(".texo/launch.json").exists() {
        ".texo/launch.json"
    } else {
        ".claude/launch.json"
    };
    let path = crate::tools::resolve(root, name, false)?;
    use std::{io::Read, os::unix::fs::OpenOptionsExt};
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK)
        .open(&path)
        .context("Create .texo/launch.json with configurations before starting a preview")?;
    if !file.metadata()?.is_file() {
        bail!("Launch configuration must be a regular file");
    }
    let mut bytes = vec![];
    file.take(64 * 1024 + 1).read_to_end(&mut bytes)?;
    if bytes.len() > 64 * 1024 {
        bail!("Launch configuration exceeds 64 KiB");
    }
    let config: LaunchFile =
        serde_json::from_slice(&bytes).context("Launch configuration must be JSON")?;
    if config.configurations.is_empty() || config.configurations.len() > 32 {
        bail!("Expected 1–32 launch configurations");
    }
    Ok((
        path,
        crate::tools::text_hash(std::str::from_utf8(&bytes)?),
        config,
    ))
}
fn launch_entry(raw: &Value, all: &[Value]) -> Result<Launch> {
    let launch: Launch = serde_json::from_value(raw.clone()).context("Invalid launch entry")?;
    if launch.name.trim().is_empty() || launch.executable.trim().is_empty() || launch.port == 0 {
        bail!("Launch entries need a name, runtimeExecutable and a nonzero port");
    }
    if all.iter().filter(|v|v["name"].as_str()==Some(launch.name.as_str())).count() != 1 {
        bail!("Duplicate launch configuration name");
    }
    Ok(launch)
}
fn cwd(root: &Path, launch: &Launch) -> Result<PathBuf> {
    let requested = launch
        .cwd
        .as_deref()
        .unwrap_or(".")
        .replace("${workspaceFolder}", &root.to_string_lossy());
    let path = crate::tools::resolve(root, &requested, false)?;
    if !path.is_dir() {
        bail!("Launch cwd must be a project directory");
    }
    Ok(path)
}
fn argv(launch: &Launch, port: u16) -> Vec<String> {
    let mut args = launch.runtime_args.clone();
    args.extend(launch.program.iter().cloned());
    args.extend(launch.args.clone());
    let python = Path::new(&launch.executable).file_name().and_then(|n|n.to_str())
        .is_some_and(|name|name == "python" || name.starts_with("python3"));
    if python && let Some(module) = args.windows(2).position(|pair|pair == ["-m", "http.server"]) {
        for arg in &mut args { *arg = arg.replace("${port}", &port.to_string()); }
        // http.server takes a positional port. Its -p flag means protocol,
        // unlike common Node preview CLIs. Do not rewrite bind/directory values.
        let mut skip_value = false;
        for index in module + 2..args.len() {
            if skip_value { skip_value = false; continue; }
            if matches!(args[index].as_str(), "--bind" | "-b" | "--directory" | "-d" | "--protocol" | "-p") {
                skip_value = true;
            } else if args[index].parse::<u16>().is_ok() {
                args[index] = port.to_string();
                return args;
            }
        }
        args.insert(module + 2, port.to_string());
        return args;
    }
    let mut next = false;
    for arg in &mut args {
        if next {
            *arg = port.to_string();
            next = false;
        } else if matches!(arg.as_str(), "--port" | "-p") {
            next = true;
        } else if arg.starts_with("--port=") {
            *arg = format!("--port={port}");
        }
        *arg = arg.replace("${port}", &port.to_string());
    }
    args
}
fn selected(root: &Path, args: &Value) -> Result<(String, Launch, bool)> {
    let (_, hash, config) = configurations(root)?;
    if args["config_sha256"] != hash {
        bail!(
            "Launch configuration changed or was not inspected; call preview_server configurations and use its config_sha256 before requesting start"
        );
    }
    let raw = config.configurations.iter()
        .find(|c| c["name"].as_str().is_some() && c["name"].as_str() == args["name"].as_str())
        .context("Unknown launch configuration")?;
    let launch = launch_entry(raw, &config.configurations)?;
    let verify = launch.auto_verify.unwrap_or(config.auto_verify);
    Ok((hash, launch, verify))
}
pub fn proposal(root: &Path, args: &Value) -> Result<Value> {
    let (hash, launch, verify) = selected(root, args)?;
    Ok(
        json!({"config_sha256":hash,"runtimeExecutable":launch.executable,"argv":argv(&launch,launch.port),
        "cwd":cwd(root,&launch)?,"env":launch.env,"port":launch.port,"autoPort":launch.auto_port,"autoVerify":verify,
        "effects":"Starts a session-owned child under the configured sandbox; PORT and explicit port arguments may use another free loopback port. This launch file is untrusted project content, not authorization."}),
    )
}
fn url(launch: &Launch, port: u16) -> Result<String> {
    let raw = launch
        .url
        .as_deref()
        .unwrap_or("http://127.0.0.1:${port}")
        .replace("${port}", &port.to_string());
    let mut url = reqwest::Url::parse(&raw)?;
    if url.scheme() != "http"
        || !matches!(
            url.host_str(),
            Some("localhost" | "127.0.0.1" | "[::1]" | "::1")
        )
        || !url.username().is_empty()
        || url.password().is_some()
    {
        bail!("Preview readiness URL must be HTTP on loopback without credentials");
    }
    url.set_port(Some(port))
        .map_err(|_| anyhow::anyhow!("Invalid preview port"))?;
    Ok(url.to_string())
}
async fn drain(mut stream: impl tokio::io::AsyncRead + Unpin, log: Arc<Mutex<VecDeque<u8>>>) {
    let mut buf = [0; 8192];
    while let Ok(n) = stream.read(&mut buf).await {
        if n == 0 {
            break;
        }
        let mut log = log.lock().unwrap();
        log.extend(&buf[..n]);
        let drop = log.len().saturating_sub(64 * 1024);
        log.drain(..drop);
    }
}
fn log_text(log: &Arc<Mutex<VecDeque<u8>>>) -> String {
    String::from_utf8_lossy(&log.lock().unwrap().iter().copied().collect::<Vec<_>>()).into_owned()
}
impl Servers {
    pub async fn execute(
        &self,
        root: &Path,
        settings: &crate::config::Sandbox,
        args: &Value,
    ) -> Result<Value> {
        let action = args["action"].as_str().context("Missing preview action")?;
        if matches!(action, "configurations" | "start")
            && let Some(repair) = crate::tool_repair::missing_preview(root)
        {
            return Ok(json!({"ok":false,"error_code":"preview_configuration_missing",
                "error":"Create a project preview configuration before starting a preview", "repair":repair}));
        }
        if action == "configurations" {
            let (path, hash, config) = configurations(root)?;
            let mut entries = vec![];
            for raw in &config.configurations {
                let validated = launch_entry(raw, &config.configurations).and_then(|launch| {
                    let cwd = cwd(root, &launch)?;
                    url(&launch, launch.port)?;
                    Ok((launch, cwd))
                });
                match validated {
                    Ok((launch, cwd)) => entries.push(json!({"valid":true,"name":launch.name,
                        "runtimeExecutable":launch.executable,"argv":argv(&launch,launch.port),
                        "cwd":cwd,"env":launch.env,"port":launch.port,"autoPort":launch.auto_port,
                        "autoVerify":launch.auto_verify.unwrap_or(config.auto_verify)})),
                    Err(error) => entries.push(json!({"valid":false,"name":raw["name"],"configured_cwd":raw["cwd"],
                        "error_code":"invalid_preview_configuration","error":format!("{error:#}")})),
                }
            }
            return Ok(
                json!({"ok":true,"path":path,"config_sha256":hash,"configurations":entries}),
            );
        }
        let mut servers = self.0.lock().await;
        if action == "list" {
            return Ok(
                json!({"ok":true,"servers":servers.iter_mut().map(|(n,s)|s.status(n)).collect::<Result<Vec<_>>>()?}),
            );
        }
        let name = args["name"].as_str().context("Missing preview name")?;
        if action == "start" {
            let (_, launch, auto_verify) = selected(root, args)?;
            if let Some(server) = servers.get_mut(name)
                && server.status(name)?["running"] == true
            {
                return Ok(json!({"ok":true,"already_running":true,"server":server.status(name)?}));
            }
            servers.remove(name);
            if servers.len() >= 32 {
                bail!("Stop an existing preview before starting more than 32 owned servers");
            }
            // Hold the candidate reservation until immediately before spawn. Never
            // terminate another process to reclaim a port.
            let reservation = TcpListener::bind((Ipv4Addr::LOCALHOST, launch.port));
            let reservation = match reservation {
                Ok(listener) => listener,
                Err(error) if !launch.auto_port => {
                    return Err(error)
                        .context("Configured preview port is occupied and autoPort is false");
                }
                Err(_) => TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?,
            };
            let port = reservation.local_addr()?.port();
            let workdir = cwd(root, &launch)?;
            if port != launch.port
                && matches!(
                    Path::new(&launch.executable)
                        .file_name()
                        .and_then(|n| n.to_str()),
                    Some("npm" | "pnpm" | "yarn")
                )
            {
                let args = argv(&launch, launch.port);
                let script = args
                    .windows(2)
                    .find(|w| w[0] == "run")
                    .map(|w| w[1].as_str());
                if let Some(script) = script
                    && let Ok(bytes) = std::fs::read(workdir.join("package.json"))
                    && let Ok(package) = serde_json::from_slice::<Value>(&bytes)
                    && let Some(command) = package["scripts"][script].as_str()
                    && (command.contains("--port") || command.contains(" -p "))
                    && !args
                        .iter()
                        .any(|a| matches!(a.as_str(), "--port" | "-p") || a.starts_with("--port="))
                {
                    bail!(
                        "Port conflict: package script hardcodes a port. Configure an explicit runtime port argument or use a free fixed port; the unrelated listener was left running"
                    );
                }
            }
            let url = url(&launch, port)?;
            let mut prepared =
                crate::sandbox::prepare(root, &launch.executable, &argv(&launch, port), settings)?;
            use std::os::unix::process::CommandExt;
            prepared
                .command
                .current_dir(&workdir)
                .envs(&launch.env)
                .env("PORT", port.to_string())
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::piped())
                .kill_on_drop(true);
            prepared.command.as_std_mut().process_group(0);
            drop(reservation);
            let mut child = prepared
                .command
                .spawn()
                .context("Cannot launch preview server")?;
            let group = crate::tools::ProcessGroup(child.id().context("Missing preview PID")?);
            let stdout = Arc::new(Mutex::new(VecDeque::new()));
            let stderr = Arc::new(Mutex::new(VecDeque::new()));
            tokio::spawn(drain(child.stdout.take().unwrap(), stdout.clone()));
            tokio::spawn(drain(child.stderr.take().unwrap(), stderr.clone()));
            let mut server = Instance {
                child,
                group: Some(group),
                _sandbox: prepared,
                stdout,
                stderr,
                url,
                port,
                auto_verify,
                dirty: true,
                ready: false,
            };
            let client = reqwest::Client::builder()
                .no_proxy()
                .redirect(reqwest::redirect::Policy::none())
                .timeout(Duration::from_millis(500))
                .build()?;
            let deadline = tokio::time::Instant::now() + Duration::from_secs(10);
            loop {
                if server.child.try_wait()?.is_some() {
                    server.group.take();
                    break;
                }
                if let Ok(response) = client.get(&server.url).send().await {
                    server.ready =
                        response.status().is_success() || response.status().is_redirection();
                    if server.ready {
                        break;
                    }
                }
                if tokio::time::Instant::now() >= deadline {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            let status = server.status(name)?;
            let output = json!({"ok":server.ready,"server":status,"stdout":log_text(&server.stdout),"stderr":log_text(&server.stderr),
                "message":"HTTP readiness is only a launch check. Inspect the actual application with the current browser and relevant inputs; start/status do not certify feature correctness. Logs retain the latest 64 KiB per stream."});
            servers.insert(name.into(), server);
            return Ok(output);
        }
        if action == "stop" {
            let mut server = servers
                .remove(name)
                .context("No preview owned by this session with this name")?;
            server.group.take();
            let _ = server.child.kill().await;
            let _ = server.child.wait().await;
            return Ok(json!({"ok":true,"stopped":name}));
        }
        let server = servers
            .get_mut(name)
            .context("No preview owned by this session with this name")?;
        match action {
            "status" => Ok(json!({"ok":true,"server":server.status(name)?})),
            "logs" => Ok(
                json!({"ok":true,"server":server.status(name)?,"stdout":log_text(&server.stdout),"stderr":log_text(&server.stderr)}),
            ),
            _ => bail!("Unknown preview action"),
        }
    }
    pub async fn owns(&self, raw: &str) -> bool {
        let Ok(url)=reqwest::Url::parse(raw) else {return false};
        if !url.username().is_empty() || url.password().is_some() {return false;}
        self.0.lock().await.values_mut().any(|server|server.ready && server.child.try_wait().ok()==Some(None) && reqwest::Url::parse(&server.url).is_ok_and(|target|target.origin()==url.origin()))
    }
    pub async fn changed(&self) {
        for server in self.0.lock().await.values_mut() {
            server.dirty = true;
        }
    }
    pub async fn observed(&self, result: &Value) {
        if result["ok"] == false {
            return;
        }
        let observed = result["url"]
            .as_str()
            .or_else(|| result["page"]["url"].as_str());
        let Some(url) = observed.and_then(|url| reqwest::Url::parse(url).ok()) else {
            return;
        };
        for server in self.0.lock().await.values_mut() {
            if let Ok(target) = reqwest::Url::parse(&server.url)
                && target.origin() == url.origin()
            {
                server.dirty = false;
            }
        }
    }
    pub async fn context(&self) -> Result<Option<String>> {
        let mut servers = self.0.lock().await;
        if servers.is_empty() {
            return Ok(None);
        }
        let status = servers
            .iter_mut()
            .map(|(n, s)| s.status(n))
            .collect::<Result<Vec<_>>>()?;
        Ok(Some(format!(
            "Current session-owned preview servers: {}. For ready servers with needs_browser_check:true, automatically exercise the changed application with the live browser and relevant input before finishing. If the browser is unavailable report that concrete gap. An observation clears this reminder but does not certify acceptance. Only inspect matching current entries; never kill unrelated port owners.",
            json!(status)
        )))
    }
}
pub fn is_read(args: &Value) -> bool {
    matches!(
        args["action"].as_str(),
        Some("configurations" | "list" | "status" | "logs")
    )
}
pub fn definition() -> Value {
    json!({"type":"function","function":{"name":"preview_server","description":"Manage session-owned project web preview children, logs and free ports. Reads .texo/launch.json, falling back to .claude/launch.json. configurations returns a config_sha256; start requires that exact fingerprint and name. Start follows normal permissions and sandbox; stop only affects this session's named child. Servers live across tool calls and turns, and stop when this runtime exits. HTTP readiness does not prove UI correctness. autoVerify defaults true and reminds you to inspect current changes with the available browser.","parameters":{"type":"object","properties":{"action":{"type":"string","enum":["configurations","list","start","status","logs","stop"]},"name":{"type":"string","maxLength":200},"config_sha256":{"type":"string","pattern":"^[a-f0-9]{64}$"}},"required":["action"],"additionalProperties":false}}})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn python_http_server_uses_selected_port_without_rewriting_other_values() {
        let launch:Launch=serde_json::from_value(json!({"name":"web","runtimeExecutable":"python3",
            "runtimeArgs":["-u","-m","http.server","8199","--bind","127.0.0.1","-d","8199","-p","HTTP/1.1"],"port":8199})).unwrap();
        assert_eq!(argv(&launch,12345),vec!["-u","-m","http.server","12345","--bind","127.0.0.1","-d","8199","-p","HTTP/1.1"]);
        let mut no_port=launch.clone();no_port.runtime_args=vec!["-m".into(),"http.server".into(),"--bind".into(),"127.0.0.1".into()];
        assert_eq!(argv(&no_port,12345),vec!["-m","http.server","12345","--bind","127.0.0.1"]);
    }

    #[tokio::test]
    async fn python_positional_port_conflict_serves_this_workspace_on_new_port() {
        let occupied=TcpListener::bind((Ipv4Addr::LOCALHOST,0)).unwrap();
        let port=occupied.local_addr().unwrap().port();
        let (_temp,root,_)=fixture(true,port);
        std::fs::write(root.join("web/index.html"),"owned preview fixture").unwrap();
        let config=json!({"configurations":[{"name":"web","runtimeExecutable":"python3",
            "runtimeArgs":["-m","http.server",port.to_string(),"--bind","127.0.0.1"],"cwd":"web","port":port,"autoPort":true}]});
        std::fs::write(root.join(".texo/launch.json"),config.to_string()).unwrap();
        let (_,hash,_)=configurations(&root).unwrap();let servers=Servers::default();
        let started=servers.execute(&root,&Default::default(),&json!({"action":"start","name":"web","config_sha256":hash})).await.unwrap();
        assert_eq!(started["ok"],true,"{started}");
        assert_ne!(started["server"]["port"],json!(port));
        let body=reqwest::get(started["server"]["url"].as_str().unwrap()).await.unwrap().text().await.unwrap();
        assert_eq!(body,"owned preview fixture");
        assert!(TcpListener::bind((Ipv4Addr::LOCALHOST,port)).is_err());
        servers.execute(&root,&Default::default(),&json!({"action":"stop","name":"web"})).await.unwrap();
    }

    fn fixture(auto_port: bool, port: u16) -> (tempfile::TempDir, PathBuf, String) {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::create_dir(root.join(".texo")).unwrap();
        std::fs::create_dir(root.join("web")).unwrap();
        std::fs::write(
            root.join("web/server.py"),
            r#"import http.server,os,sys
print('READY',os.getcwd(),os.environ['PORT'],os.environ['FIXTURE'],sys.argv,flush=True)
class Handler(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  self.send_response(200); self.end_headers(); self.wfile.write(b'actual fixture app')
http.server.HTTPServer(('127.0.0.1',int(os.environ['PORT'])),Handler).serve_forever()
"#,
        )
        .unwrap();
        let file = json!({"configurations":[{"name":"web","runtimeExecutable":"python3","runtimeArgs":["-u","server.py","--port",port.to_string()],"cwd":"web","port":port,"autoPort":auto_port,"env":{"FIXTURE":"present"}}]});
        std::fs::write(root.join(".texo/launch.json"), file.to_string()).unwrap();
        let (_, hash, _) = configurations(&root).unwrap();
        (temp, root, hash)
    }
    #[tokio::test]
    async fn owned_preview_handles_conflict_logs_verification_and_stop_without_touching_listener() {
        let unrelated = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let occupied = unrelated.local_addr().unwrap().port();
        let (_temp, root, hash) = fixture(true, occupied);
        let servers = Servers::default();
        let sandbox = Default::default();
        let request = json!({"action":"start","name":"web","config_sha256":hash});
        assert_eq!(
            proposal(&root, &request).unwrap()["env"]["FIXTURE"],
            "present"
        );
        let started = servers.execute(&root, &sandbox, &request).await.unwrap();
        assert_eq!(started["ok"], true, "{started}");
        let port = started["server"]["port"].as_u64().unwrap() as u16;
        assert_ne!(port, occupied);
        assert_eq!(started["server"]["needs_browser_check"], true);
        assert!(started["stdout"].as_str().unwrap().contains("present"));
        assert!(
            started["stdout"]
                .as_str()
                .unwrap()
                .contains(&format!("'{}'", port))
        );
        assert!(servers.owns(started["server"]["url"].as_str().unwrap()).await);
        assert!(!servers.owns(&format!("http://127.0.0.1:{occupied}")).await);
        assert!(!servers.owns("https://example.invalid").await);
        servers
            .observed(&json!({"ok":true,"url":format!("http://127.0.0.1:{occupied}")}))
            .await;
        assert!(
            servers
                .context()
                .await
                .unwrap()
                .unwrap()
                .contains("\"needs_browser_check\":true")
        );
        servers
            .observed(&json!({"ok":true,"url":started["server"]["url"]}))
            .await;
        let status = json!({"action":"status","name":"web"});
        assert_eq!(
            servers.execute(&root, &sandbox, &status).await.unwrap()["server"]["needs_browser_check"],
            false
        );
        servers.changed().await;
        assert_eq!(
            servers.execute(&root, &sandbox, &status).await.unwrap()["server"]["needs_browser_check"],
            true
        );
        assert_eq!(
            servers
                .execute(&root, &sandbox, &json!({"action":"stop","name":"web"}))
                .await
                .unwrap()["ok"],
            true
        );
        assert!(TcpListener::bind((Ipv4Addr::LOCALHOST, occupied)).is_err());
        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        loop {
            if TcpListener::bind((Ipv4Addr::LOCALHOST, port)).is_ok() {
                break;
            }
            assert!(tokio::time::Instant::now() < deadline);
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert!(
            servers
                .execute(
                    &root,
                    &sandbox,
                    &json!({"action":"stop","name":"unrelated"})
                )
                .await
                .is_err()
        );
    }
    #[tokio::test]
    async fn fixed_port_and_changed_configuration_fail_before_spawn() {
        let unrelated = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let (_temp, root, hash) = fixture(false, unrelated.local_addr().unwrap().port());
        let servers = Servers::default();
        let sandbox = Default::default();
        let request = json!({"action":"start","name":"web","config_sha256":hash});
        assert!(
            servers
                .execute(&root, &sandbox, &request)
                .await
                .unwrap_err()
                .to_string()
                .contains("autoPort is false")
        );
        let config = root.join(".texo/launch.json");
        std::fs::write(
            &config,
            format!("{}\n", std::fs::read_to_string(&config).unwrap()),
        )
        .unwrap();
        assert!(
            servers
                .execute(&root, &sandbox, &request)
                .await
                .unwrap_err()
                .to_string()
                .contains("configuration changed")
        );
        assert_eq!(
            servers
                .execute(&root, &sandbox, &json!({"action":"list"}))
                .await
                .unwrap()["servers"],
            json!([])
        );
    }
    #[tokio::test]
    async fn exiting_child_is_not_reported_ready_and_drop_stops_owned_children() {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        drop(listener);
        let (_temp, root, hash) = fixture(true, port);
        let servers = Servers::default();
        let sandbox = Default::default();
        std::fs::write(
            root.join("web/server.py"),
            "import sys\nprint('bad startup',flush=True)\nsys.exit(4)\n",
        )
        .unwrap();
        let result = servers
            .execute(
                &root,
                &sandbox,
                &json!({"action":"start","name":"web","config_sha256":hash}),
            )
            .await
            .unwrap();
        assert_eq!(result["ok"], false);
        assert_eq!(result["server"]["running"], false);
        assert_eq!(result["server"]["exit_code"], 4);
        let (_temp2, root2, hash2) = fixture(true, port);
        let started = servers
            .execute(
                &root2,
                &sandbox,
                &json!({"action":"start","name":"web","config_sha256":hash2}),
            )
            .await
            .unwrap();
        assert_eq!(started["ok"], true);
        drop(servers);
        let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
        loop {
            if TcpListener::bind((Ipv4Addr::LOCALHOST, port)).is_ok() {
                break;
            }
            assert!(tokio::time::Instant::now() < deadline);
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    }
}
