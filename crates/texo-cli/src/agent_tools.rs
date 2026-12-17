//!
//!
//!
//!
//!
//!
//!

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use serde::Serialize;
use serde_json::Value;
use tokio::io::{AsyncBufReadExt, BufReader};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Tool {
    Claude,
    Codex,
    OpenCode,
    Kimi,
    Grok,
    Antigravity,
    MiniMax,
    DeepSeek,
    DeepSeekTui,
}

impl Tool {
    pub fn parse(text: &str) -> Option<Tool> {
        match text.trim().to_ascii_lowercase().as_str() {
            "claude" | "claude-code" => Some(Tool::Claude),
            "codex" => Some(Tool::Codex),
            "opencode" => Some(Tool::OpenCode),
            "kimi" | "kimi-code" => Some(Tool::Kimi),
            "grok" | "grok-build" => Some(Tool::Grok),
            "minimax" | "minimax-code" | "mcode" => Some(Tool::MiniMax),
            "antigravity" | "agy" => Some(Tool::Antigravity),
            "deepseek" | "dsh" => Some(Tool::DeepSeek),
            "deepseek-tui" | "dsh-tui" => Some(Tool::DeepSeekTui),
            _ => None,
        }
    }

    pub fn id(self) -> &'static str {
        match self {
            Tool::Claude => "claude",
            Tool::Codex => "codex",
            Tool::OpenCode => "opencode",
            Tool::Kimi => "kimi",
            Tool::Grok => "grok",
            Tool::MiniMax => "minimax",
            Tool::Antigravity => "antigravity",
            Tool::DeepSeek => "deepseek",
            Tool::DeepSeekTui => "deepseek-tui",
        }
    }

    fn bin(self) -> &'static str {
        match self {
            Tool::DeepSeek => "dsh",
            Tool::DeepSeekTui => "dsh-tui",
            Tool::MiniMax => "mcode",
            Tool::Antigravity => "agy",
            _ => self.id(),
        }
    }

    fn name(self) -> &'static str {
        match self {
            Tool::Claude => "Claude Code",
            Tool::Codex => "Codex",
            Tool::OpenCode => "OpenCode",
            Tool::Kimi => "Kimi Code",
            Tool::Grok => "Grok Build",
            Tool::MiniMax => "MiniMax Code",
            Tool::Antigravity => "Antigravity",
            Tool::DeepSeek => "DeepSeek",
            Tool::DeepSeekTui => "DeepSeek TUI",
        }
    }

    fn override_var(self) -> &'static str {
        match self {
            Tool::Claude => "TEXO_CLAUDE_BIN",
            Tool::Codex => "TEXO_CODEX_BIN",
            Tool::OpenCode => "TEXO_OPENCODE_BIN",
            Tool::Kimi => "TEXO_KIMI_BIN",
            Tool::Grok => "TEXO_GROK_BIN",
            Tool::MiniMax => "TEXO_MINIMAX_BIN",
            Tool::Antigravity => "TEXO_ANTIGRAVITY_BIN",
            Tool::DeepSeek => "TEXO_DSH_BIN",
            Tool::DeepSeekTui => "TEXO_DSH_TUI_BIN",
        }
    }

    fn install_command(self) -> String {
        match self {
            Tool::Claude => "curl -fsSL https://claude.ai/install.sh | bash".into(),
            Tool::Codex => "curl -fsSL https://chatgpt.com/codex/install.sh | CODEX_NON_INTERACTIVE=1 sh".into(),
            Tool::OpenCode => "curl -fsSL https://opencode.ai/v2/install | bash".into(),
            Tool::Kimi => "curl -fsSL https://code.kimi.com/kimi-code/install.sh | bash".into(),
            Tool::Grok => "curl -fsSL https://x.ai/cli/install.sh | bash".into(),
            Tool::MiniMax => "curl -fsSL https://filecdn.minimax.chat/public/install.sh | bash".into(),
            Tool::Antigravity => "curl -fsSL https://antigravity.google/cli/install.sh | bash".into(),
            Tool::DeepSeekTui => "npm install -g @deepseek-ai/dsh @deepseek-harness-tui/dsh-tui".into(),
            Tool::DeepSeek => format!(
                "npm installs {} into {}/dsh (installs Node into {}/node first if missing)",
                crate::deepseek_app::NPM_PACKAGE,
                crate::deepseek_app::managed_root().display(),
                crate::deepseek_app::managed_root().display()
            ),
        }
    }

    fn install_script(self) -> Option<String> {
        if self == Tool::DeepSeek {
            return crate::deepseek_app::install_script();
        }
        let cmd = self.install_command();
        if let Some((fetch, runner)) = cmd.split_once(" | ") {
            return Some(format!(
                "set -eu\nscript=\"$({fetch})\"\n[ -n \"$script\" ] || {{ echo 'Downloaded installer script is empty' >&2; exit 1; }}\nprintf '%s\\n' \"$script\" | {runner}"
            ));
        }
        Some(cmd)
    }

    fn self_update(self) -> &'static str {
        match self {
            Tool::Claude | Tool::Codex => "update",
            Tool::OpenCode => "upgrade",
            Tool::Kimi => "upgrade --yes",
            Tool::Grok | Tool::Antigravity | Tool::MiniMax => "update",
            Tool::DeepSeek | Tool::DeepSeekTui => "update",
        }
    }

    fn npm_package(self) -> &'static str {
        match self {
            Tool::Claude => "@anthropic-ai/claude-code",
            Tool::Codex => "@openai/codex",
            Tool::OpenCode => "@opencode/cli",
            Tool::Kimi => "@moonshot-ai/kimi-code",
            Tool::Grok => "@xai-official/grok",
            // Antigravity uses its official release manifest, never npm.
            Tool::Antigravity => "",
            Tool::MiniMax => "@minimax-ai/code",
            Tool::DeepSeek => crate::deepseek_app::NPM_PACKAGE,
            Tool::DeepSeekTui => "@deepseek-harness-tui/dsh-tui",
        }
    }

    fn native_markers(self) -> &'static [&'static str] {
        match self {
            Tool::Claude => &["/.local/share/claude/", "/.claude/local/"],
            Tool::Codex => &["/.codex/packages/standalone/"],
            Tool::OpenCode => &["/.opencode/bin/", "/.local/bin/"],
            Tool::DeepSeek | Tool::DeepSeekTui => &[],
            Tool::Kimi => &["/.kimi-code/bin/"],
            Tool::Antigravity => &["/.local/bin/"],
            Tool::MiniMax => &["/.minimax-code/"],
            Tool::Grok => &["/.grok/downloads/", "/.grok/bin/"],
        }
    }
}

const FALLBACK_DIRS: &[&str] = &[
    "~/.local/bin",
    "~/.opencode/bin",
    "~/.kimi-code/bin",
    "~/.minimax-code/bin",
    "~/.grok/bin",
    "~/.claude/local",
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/home/linuxbrew/.linuxbrew/bin",
    "~/.bun/bin",
    "~/bin",
];

///
pub fn program(tool: Tool) -> String {
    if let Ok(bin) = std::env::var(tool.override_var())
        && !bin.trim().is_empty()
    {
        return bin;
    }
    let path = std::env::var_os("PATH");
    match locate(tool.bin(), path.as_deref(), home().as_deref()) {
        Some((found, false)) => found.display().to_string(),
        _ => tool.bin().to_string(),
    }
}

fn locate(name: &str, path: Option<&std::ffi::OsStr>, home: Option<&Path>) -> Option<(PathBuf, bool)> {
    if let Some(path) = path
        && let Some(found) = std::env::split_paths(path).map(|dir| dir.join(name)).find(|p| is_executable(p))
    {
        return Some((found, true));
    }
    FALLBACK_DIRS
        .iter()
        .filter_map(|dir| match dir.strip_prefix("~/") {
            Some(rest) => home.map(|home| home.join(rest)),
            None => Some(PathBuf::from(dir)),
        })
        .map(|dir| dir.join(name))
        .find(|p| is_executable(p))
        .map(|found| (found, false))
}

fn is_executable(path: &Path) -> bool {
    path.is_file() && rustix::fs::access(path, rustix::fs::Access::EXEC_OK).is_ok()
}

fn home() -> Option<PathBuf> {
    std::env::var_os("HOME").map(PathBuf::from)
}


const CAPTURE: &str = "printf '__ctx_env_begin__\\n'; exec env -0";
const MARKER: &[u8] = b"__ctx_env_begin__\n";

struct Env {
    vars: Vec<(String, String)>,
}

impl Env {
    async fn capture() -> Env {
        let probe = tokio::process::Command::new(texo_proto::login_shell())
            .args(["-l", "-i", "-c", CAPTURE])
            .stdin(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true)
            .output();
        let captured = match tokio::time::timeout(Duration::from_secs(15), probe).await {
            Ok(Ok(out)) => parse_env(&out.stdout),
            _ => None,
        };
        let vars = captured.unwrap_or_else(|| {
            std::env::vars_os()
                .filter_map(|(k, v)| Some((k.into_string().ok()?, v.into_string().ok()?)))
                .collect()
        });
        Env {
            vars: vars
                .into_iter()
                .filter(|(k, _)| !matches!(k.as_str(), "PWD" | "OLDPWD" | "SHLVL" | "_" | "TEXO_SESSION"))
                .collect(),
        }
    }

    fn get(&self, key: &str) -> Option<&str> {
        self.vars.iter().find(|(k, _)| k == key).map(|(_, v)| v.as_str())
    }

    fn path(&self) -> Option<OsString> {
        self.get("PATH").map(OsString::from)
    }

    fn home(&self) -> Option<PathBuf> {
        self.get("HOME").map(PathBuf::from).or_else(home)
    }
}

fn parse_env(out: &[u8]) -> Option<Vec<(String, String)>> {
    let start = out.windows(MARKER.len()).position(|w| w == MARKER)? + MARKER.len();
    let vars: Vec<(String, String)> = out[start..]
        .split(|b| *b == 0)
        .filter_map(|entry| std::str::from_utf8(entry).ok())
        .filter_map(|text| text.split_once('='))
        .filter(|(k, _)| !k.is_empty())
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();
    vars.iter().any(|(k, _)| k == "PATH").then_some(vars)
}


#[derive(Clone, Debug, PartialEq, Eq)]
enum Method {
    Cask(String),
    Formula(String),
    Npm,
    Bun,
    Native,
    Unknown,
}

impl Method {
    fn key(&self) -> &'static str {
        match self {
            Method::Cask(_) => "homebrew-cask",
            Method::Formula(_) => "homebrew",
            Method::Npm => "npm",
            Method::Bun => "bun",
            Method::Native => "native",
            Method::Unknown => "unknown",
        }
    }

    fn label(&self) -> String {
        match self {
            Method::Cask(cask) => format!("Homebrew cask {cask}"),
            Method::Formula(formula) => format!("Homebrew {formula}"),
            Method::Npm => "global npm package".into(),
            Method::Bun => "global bun package".into(),
            Method::Native => "official installer".into(),
            Method::Unknown => "unknown installation method".into(),
        }
    }
}

fn method_of(tool: Tool, resolved: &Path) -> Method {
    if tool == Tool::DeepSeek {
        let root = crate::deepseek_app::managed_root();
        let root = std::fs::canonicalize(&root).unwrap_or(root);
        if resolved.starts_with(&root) {
            return Method::Native;
        }
    }
    let text = resolved.to_string_lossy();
    if let Some(cask) = segment_after(&text, "/Caskroom/") {
        return Method::Cask(cask.to_string());
    }
    if let Some(formula) = segment_after(&text, "/Cellar/") {
        return Method::Formula(formula_name(&text, formula));
    }
    if text.contains("/node_modules/") {
        return if text.contains("/.bun/") { Method::Bun } else { Method::Npm };
    }
    if tool.native_markers().iter().any(|marker| text.contains(marker)) {
        return Method::Native;
    }
    Method::Unknown
}

fn segment_after<'a>(text: &'a str, marker: &str) -> Option<&'a str> {
    let rest = &text[text.find(marker)? + marker.len()..];
    let segment = rest.split('/').next()?;
    let safe = !segment.is_empty()
        && segment.chars().all(|c| c.is_ascii_alphanumeric() || "@._+-".contains(c));
    safe.then_some(segment)
}

fn formula_name(text: &str, formula: &str) -> String {
    let receipt = text
        .find("/Cellar/")
        .map(|at| &text[..at + "/Cellar/".len()])
        .and_then(|cellar| {
            let rest = &text[cellar.len()..];
            let mut parts = rest.split('/');
            let (name, version) = (parts.next()?, parts.next()?);
            Some(PathBuf::from(format!("{cellar}{name}/{version}/INSTALL_RECEIPT.json")))
        });
    let tap = receipt
        .and_then(|path| std::fs::read(path).ok())
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .and_then(|receipt| receipt.pointer("/source/tap").and_then(Value::as_str).map(str::to_string));
    match tap {
        Some(tap)
            if tap != "homebrew/core"
                && tap.chars().all(|c| c.is_ascii_alphanumeric() || "/._-".contains(c)) =>
        {
            format!("{tap}/{formula}")
        }
        _ => formula.to_string(),
    }
}

fn upgrade_command(tool: Tool, method: &Method, path: &Path) -> String {
    if tool == Tool::DeepSeek {
        return match method {
            Method::Native => crate::deepseek_app::upgrade_script(),
            _ => format!("npm install -g {}@latest", tool.npm_package()),
        };
    }
    match (tool, method) {
        (Tool::MiniMax, _) => "texo agent-tools upgrade minimax".to_string(),
        (_, Method::Cask(cask)) => format!("brew upgrade --cask {cask}"),
        (_, Method::Formula(formula)) => format!("brew upgrade {formula}"),
        _ => format!("{} {}", shell_quote(&path.display().to_string()), tool.self_update()),
    }
}

fn shell_quote(text: &str) -> String {
    format!("'{}'", text.replace('\'', r"'\''"))
}


pub(super) fn version_in(output: &str) -> Option<String> {
    output
        .split_whitespace()
        .map(|word| word.trim_start_matches('v').trim_end_matches([',', ')', ';']))
        .find(|word| word.starts_with(|c: char| c.is_ascii_digit()) && word.contains('.'))
        .map(str::to_string)
}

fn clean_tag(tag: &str) -> String {
    let tag = tag.trim();
    let start = tag.find(|c: char| c.is_ascii_digit()).unwrap_or(0);
    tag[start..].to_string()
}

fn is_newer(candidate: &str, current: &str) -> bool {
    fn parts(v: &str) -> (Vec<u64>, bool) {
        let v = v.trim().trim_start_matches('v');
        let (core, pre) = match v.find(['-', '+']) {
            Some(at) => (&v[..at], v[at..].starts_with('-')),
            None => (v, false),
        };
        let numbers = core.split('.').map_while(|part| part.parse().ok()).collect();
        (numbers, pre)
    }
    let (a, a_pre) = parts(candidate);
    let (b, b_pre) = parts(current);
    if a.is_empty() || b.is_empty() {
        return false;
    }
    let width = a.len().max(b.len());
    let pad = |v: &[u64]| (0..width).map(|i| v.get(i).copied().unwrap_or(0)).collect::<Vec<_>>();
    match pad(&a).cmp(&pad(&b)) {
        std::cmp::Ordering::Greater => true,
        std::cmp::Ordering::Less => false,
        std::cmp::Ordering::Equal => b_pre && !a_pre,
    }
}

async fn installed_version(tool: Tool, path: &Path, env: &Env) -> Option<String> {
    let mut command = tokio::process::Command::new(path);
    command.arg(if tool == Tool::DeepSeekTui { "version" } else { "--version" }).stdin(Stdio::null()).stderr(Stdio::null()).kill_on_drop(true);
    let mut search = env.path().unwrap_or_default();
    if tool == Tool::DeepSeek {
        let mut joined = crate::deepseek_app::managed_node_bin().into_os_string();
        joined.push(":");
        joined.push(search);
        search = joined;
    }
    command.env("PATH", search);
    let out = tokio::time::timeout(Duration::from_secs(20), command.output()).await.ok()?.ok()?;
    version_in(&String::from_utf8_lossy(&out.stdout))
}


fn http(env: &Env) -> reqwest::Client {
    let proxy = ["https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY"]
        .iter()
        .find_map(|key| env.get(key))
        .filter(|url| url.starts_with("http://") || url.starts_with("https://"))
        .and_then(|url| reqwest::Proxy::https(url).ok())
        .map(|proxy| {
            let bypass = env.get("no_proxy").or_else(|| env.get("NO_PROXY")).unwrap_or_default();
            proxy.no_proxy(reqwest::NoProxy::from_string(bypass))
        });
    let mut builder = reqwest::Client::builder()
        .user_agent(concat!("texo/", env!("CARGO_PKG_VERSION")))
        .timeout(Duration::from_secs(10))
        .no_proxy();
    if let Some(proxy) = proxy {
        builder = builder.proxy(proxy);
    }
    builder.build().unwrap_or_default()
}

///
fn claude_channel() -> &'static str {
    let setting = std::fs::read(crate::claude_costs::settings_path())
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok())
        .and_then(|settings| settings.get("autoUpdatesChannel").and_then(Value::as_str).map(str::to_string));
    match setting.as_deref() {
        Some("stable") => "stable",
        _ => "latest",
    }
}

async fn latest(client: &reqwest::Client, tool: Tool, method: &Method, version: Option<&str>) -> Result<String> {
    // V1 machines keep their existing release channel; upgrading them to V2 requires a package migration.
    if tool == Tool::OpenCode && version.is_some_and(|v| v.starts_with("1.")) {
        let body = get_json(client, "https://registry.npmjs.org/opencode-ai/latest").await?;
        return body.get("version").and_then(Value::as_str).map(str::to_string)
            .context("OpenCode V1 package metadata has no version");
    }
    match (tool, method) {
        (Tool::Antigravity, _) => {
            let os = if cfg!(target_os = "macos") { "darwin" } else { "linux" };
            let arch = if cfg!(target_arch = "aarch64") { "arm64" } else { "amd64" };
            let libc = if cfg!(target_env = "musl") { "_musl" } else { "" };
            let body = get_json(client, &format!("https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/{os}_{arch}{libc}.json")).await?;
            body["version"].as_str().and_then(version_in).context("Antigravity release channel has no version")
        }
        (Tool::Grok, Method::Native | Method::Unknown) => {
            let text = client.get("https://x.ai/cli/stable").send().await?.error_for_status()?.text().await?;
            version_in(&text).context("Grok Build release channel has no version")
        }
        (Tool::Kimi, Method::Native | Method::Unknown) => {
            let text = client.get("https://code.kimi.com/kimi-code/latest")
                .send().await?.error_for_status()?.text().await?;
            version_in(&text).context("Kimi Code release channel has no version")
        }
        (Tool::OpenCode, Method::Formula(formula)) if formula.ends_with("opencode-v2") =>
            npm_latest(client, tool, "latest").await,
        (Tool::OpenCode, Method::Native | Method::Unknown) => npm_latest(client, tool, "latest").await,
        (Tool::DeepSeek | Tool::DeepSeekTui, _) => npm_latest(client, tool, "latest").await,
        (_, Method::Cask(cask)) => {
            let body = get_json(client, &format!("https://formulae.brew.sh/api/cask/{cask}.json")).await?;
            let version = body.get("version").and_then(Value::as_str).context("cask has no version")?;
            Ok(version.split(',').next().unwrap_or(version).to_string())
        }
        (_, Method::Formula(formula)) if !formula.contains('/') => {
            let body = get_json(client, &format!("https://formulae.brew.sh/api/formula/{formula}.json")).await?;
            body.pointer("/versions/stable")
                .and_then(Value::as_str)
                .map(str::to_string)
                .context("formula has no versions.stable")
        }
        (Tool::Kimi | Tool::Grok | Tool::MiniMax, _) => npm_latest(client, tool, "latest").await,
        (Tool::Claude, Method::Npm | Method::Bun) => npm_latest(client, tool, claude_channel()).await,
        (Tool::Claude, _) => {
            let url = format!("https://downloads.claude.ai/claude-code-releases/{}", claude_channel());
            let text = client.get(url).send().await?.error_for_status()?.text().await?;
            let version = text.trim();
            if version.is_empty() || !version.starts_with(|c: char| c.is_ascii_digit()) {
                bail!("Release channel did not return a version: {}", version.chars().take(60).collect::<String>());
            }
            Ok(version.to_string())
        }
        (_, Method::Npm | Method::Bun) => npm_latest(client, tool, "latest").await,
        (Tool::Codex | Tool::OpenCode, _) => {
            let repo = if tool == Tool::Codex { "openai/codex" } else { "anomalyco/opencode" };
            match get_json(client, &format!("https://api.github.com/repos/{repo}/releases/latest")).await {
                Ok(body) => body
                    .get("tag_name")
                    .and_then(Value::as_str)
                    .map(clean_tag)
                    .context("release has no tag_name"),
                Err(_) => npm_latest(client, tool, "latest").await,
            }
        }
    }
}

async fn npm_latest(client: &reqwest::Client, tool: Tool, tag: &str) -> Result<String> {
    let body = get_json(client, &format!("https://registry.npmjs.org/{}/{tag}", tool.npm_package())).await?;
    body.get("version").and_then(Value::as_str).map(str::to_string).context("npm package metadata has no version")
}

async fn get_json(client: &reqwest::Client, url: &str) -> Result<Value> {
    let response = client.get(url).send().await.with_context(|| format!("Cannot connect to {url}"))?;
    let status = response.status();
    if !status.is_success() {
        bail!("{url} returned {status}");
    }
    response.json().await.with_context(|| format!("{url} did not return JSON"))
}


#[derive(Debug, Serialize)]
struct Status {
    id: &'static str,
    name: &'static str,
    installed: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    path: Option<String>,
    on_path: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    method: Option<&'static str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    method_label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    latest: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    latest_error: Option<String>,
    update_available: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    upgrade_command: Option<String>,
    install_command: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    auth_mode: Option<String>,
    #[serde(skip)]
    method_value: Option<Method>,
    #[serde(skip)]
    resolved: Option<PathBuf>,
}

fn locate_tool(tool: Tool, env: &Env) -> Option<(PathBuf, bool)> {
    match std::env::var(tool.override_var()) {
        Ok(bin) if !bin.trim().is_empty() => {
            let path = PathBuf::from(&bin);
            if bin.contains('/') {
                is_executable(&path).then_some((path, true))
            } else {
                locate(&bin, env.path().as_deref(), env.home().as_deref())
            }
        }
        _ => locate(tool.bin(), env.path().as_deref(), env.home().as_deref()).or_else(|| {
            (tool == Tool::DeepSeek)
                .then(crate::deepseek_app::managed_install)
                .flatten()
                .map(|found| (found, false))
        }),
    }
}

async fn inspect(tool: Tool, env: &Env, client: Option<&reqwest::Client>, paths_only: bool) -> Status {
    let located = locate_tool(tool, env);
    let mut status = Status {
        id: tool.id(),
        name: tool.name(),
        installed: located.is_some(),
        path: None,
        on_path: false,
        version: None,
        method: None,
        method_label: None,
        latest: None,
        latest_error: None,
        update_available: false,
        upgrade_command: None,
        install_command: tool.install_command(),
        auth_mode: None,
        method_value: None,
        resolved: None,
    };
    let Some((path, on_path)) = located else {
        return status;
    };
    let resolved = std::fs::canonicalize(&path).unwrap_or_else(|_| path.clone());
    let method = method_of(tool, &resolved);
    // Installation and auth routing depend on the resolved executable, not its version output.
    let version = if paths_only { None } else { installed_version(tool, &path, env).await };
    let latest = match client {
        Some(client) => Some(latest(client, tool, &method, version.as_deref()).await),
        None => None,
    };
    match latest {
        Some(Ok(latest)) => status.latest = Some(latest),
        Some(Err(error)) => status.latest_error = Some(format!("{error:#}")),
        None => {}
    }
    status.update_available = match (&status.latest, &version) {
        (Some(latest), Some(version)) => is_newer(latest, version),
        _ => false,
    };
    status.upgrade_command = Some(upgrade_command(tool, &method, &path));
    status.path = Some(path.display().to_string());
    status.on_path = on_path;
    status.version = version;
    status.method = Some(method.key());
    status.method_label = Some(match (tool, &method) {
        (Tool::DeepSeek, Method::Native) => "managed by texo".into(),
        _ => method.label(),
    });
    status.method_value = Some(method);
    status.resolved = Some(resolved);
    if tool == Tool::Claude {
        status.auth_mode = Some(detect_claude_auth_mode(env));
    }
    status
}

/// Detect whether local Claude Code uses consumer OAuth or an explicit API/cloud provider.
/// Never reads or prints raw secrets/tokens.
fn detect_claude_auth_mode(env: &Env) -> String {
    let home_dir = env.home();
    let config_dir = match env.get("CLAUDE_CONFIG_DIR").filter(|v| !v.trim().is_empty()) {
        Some(dir) => PathBuf::from(dir),
        None => match &home_dir {
            Some(h) => h.join(".claude"),
            None => return "unknown".into(),
        },
    };
    let metadata_path = if env.get("CLAUDE_CONFIG_DIR").is_some_and(|v| !v.trim().is_empty()) {
        config_dir.join(".claude.json")
    } else {
        config_dir.parent().unwrap_or(&config_dir).join(".claude.json")
    };
    detect_claude_auth_mode_at(env, &config_dir, &metadata_path)
}

fn detect_claude_auth_mode_at(env: &Env, config_dir: &Path, metadata_path: &Path) -> String {
    let settings = std::fs::read(config_dir.join("settings.json"))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());

    let active_value = |key: &str| -> bool {
        env.get(key)
            .is_some_and(|v| !v.trim().is_empty() && v.trim() != "0")
            || settings.as_ref().is_some_and(|s| {
                s["env"][key]
                    .as_str()
                    .is_some_and(|v| !v.trim().is_empty() && v.trim() != "0")
            })
    };

    if active_value("CLAUDE_CODE_USE_BEDROCK") {
        return "bedrock".into();
    }
    if active_value("CLAUDE_CODE_USE_VERTEX") {
        return "vertex".into();
    }
    if active_value("CLAUDE_CODE_USE_FOUNDRY") {
        return "foundry".into();
    }
    let has_api_key_helper = settings
        .as_ref()
        .and_then(|s| s["apiKeyHelper"].as_str())
        .is_some_and(|v| !v.trim().is_empty());
    if has_api_key_helper || active_value("ANTHROPIC_API_KEY") || active_value("ANTHROPIC_AUTH_TOKEN") {
        return "api_key".into();
    }

    if active_value("CLAUDE_CODE_OAUTH_TOKEN") {
        return "oauth".into();
    }
    if let Ok(bytes) = std::fs::read(metadata_path)
        && let Ok(meta) = serde_json::from_slice::<Value>(&bytes)
    {
        let has_uuid = meta["oauthAccount"]["accountUuid"]
            .as_str()
            .is_some_and(|s| !s.trim().is_empty());
        let has_email = meta["oauthAccount"]["emailAddress"]
            .as_str()
            .is_some_and(|s| !s.trim().is_empty());
        if has_uuid || has_email {
            return "oauth".into();
        }
    }
    "unknown".into()
}

/// Resolve exactly the login environment used by native sessions. This only
/// inspects an installed executable; it never installs/upgrades or reads secrets.
pub(crate) async fn routing_program(tool: Tool) -> Result<(PathBuf, Vec<(String, String)>, Option<String>)> {
    let environment = Env::capture().await;
    let (path, _) = locate_tool(tool, &environment).context("Agent is not installed or not executable")?;
    let version = installed_version(tool, &path, &environment).await;
    Ok((path, environment.vars, version))
}

pub async fn check(json: bool, offline: bool, paths_only: bool) -> Result<()> {
    let env = Env::capture().await;
    let client = (!offline).then(|| http(&env));
    let providers = [Tool::Claude, Tool::Codex, Tool::OpenCode, Tool::DeepSeek, Tool::Kimi,
        Tool::Grok, Tool::Antigravity, Tool::DeepSeekTui, Tool::MiniMax];
    let tools = futures_util::future::join_all(
        providers.map(|tool| inspect(tool, &env, client.as_ref(), paths_only)),
    ).await;
    if json {
        println!("{}", serde_json::json!({ "tools": tools }));
        return Ok(());
    }
    for status in &tools {
        println!("{}", describe(status));
    }
    Ok(())
}

fn describe(status: &Status) -> String {
    let Some(path) = &status.path else {
        return format!("{:<12} not installed    texo agent-tools install {}", status.name, status.id);
    };
    let version = status.version.as_deref().unwrap_or("Version unavailable");
    let method = status.method_label.as_deref().unwrap_or_default();
    let mut line = format!("{:<12} {version:<10} {method} · {path}", status.name);
    if !status.on_path {
        line.push_str("(not on PATH)");
    }
    match (&status.latest, &status.latest_error) {
        (Some(latest), _) if status.update_available => {
            line.push_str(&format!("\n{:<12} update available: {latest}; texo agent-tools upgrade {}", "", status.id));
        }
        (Some(_), _) => line.push_str("  Up to date"),
        (None, Some(error)) => line.push_str(&format!("\n{:<12} could not check for updates: {error}", "")),
        (None, None) => {}
    }
    line
}


#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Action {
    Install,
    Upgrade,
}

pub async fn act(action: Action, tool: &str) -> Result<()> {
    let tool = Tool::parse(tool).with_context(|| format!("Unknown {tool}: supported tools are claude, codex, opencode, deepseek, deepseek-tui, kimi, grok, antigravity, minimax"))?;
    let env = Env::capture().await;
    let client = http(&env);
    let before = inspect(tool, &env, Some(&client), false).await;
    let command = match (action, &before.path) {
        (Action::Install, Some(path)) => {
            println!(
                "✓ {} is already installed: {} {path}",
                tool.name(),
                before.version.as_deref().unwrap_or("Version unavailable")
            );
            return Ok(());
        }
        (Action::Install, None) => tool.install_script().with_context(|| {
            format!("No installer for this machine ({}-{}); install manually", std::env::consts::OS, std::env::consts::ARCH)
        })?,
        (Action::Upgrade, None) => {
            bail!("{} is not installed; run texo agent-tools install {} first", tool.name(), tool.id())
        }
        (Action::Upgrade, Some(_))
            if !before.update_available && before.latest.is_some() && before.version.is_some() =>
        {
            println!("✓ {} is up to date: {}", tool.name(), before.version.as_deref().unwrap_or("?"));
            return Ok(());
        }
        (Action::Upgrade, Some(_)) => before.upgrade_command.clone().unwrap_or_default(),
    };
    if action == Action::Upgrade && tool == Tool::MiniMax {
        return upgrade_minimax(&before, &env).await;
    }
    match (tool, action) {
        (Tool::DeepSeek, Action::Install) => println!("{}", tool.install_command()),
        (Tool::DeepSeek, _) => println!("npm install -g {}@latest", tool.npm_package()),
        (_, Action::Install) => println!("$ {}", tool.install_command()),
        _ => println!("$ {command}"),
    }
    let code = run_streaming(&command, &env).await?;
    let after = inspect(tool, &Env::capture().await, None, false).await;
    if code != 0 {
        let shown = if action == Action::Install { tool.install_command() } else { command };
        bail!("`{shown}` exited with code {code}");
    }
    match action {
        Action::Install => {
            let Some(path) = &after.path else {
                bail!("Installation command finished, but {} was not found (installer output is above)", tool.id());
            };
            println!(
                "✓ Installed: {} {} · {path}",
                tool.name(),
                after.version.as_deref().unwrap_or("Version unavailable")
            );
            if !after.on_path {
                let dir = Path::new(path).parent().map(|d| d.display().to_string()).unwrap_or_default();
                println!(
                    "  It is not on the login shell PATH: panels can use it; add {dir} to PATH (for example in ~/.zshrc) to use the terminal TUI"
                );
            }
        }
        Action::Upgrade => {
            let now = after.version.as_deref().unwrap_or("?");
            if let Some(latest) = &before.latest
                && after.version.as_deref().is_none_or(|v| is_newer(latest, v))
            {
                bail!("Upgrade command finished, but version is still {now} (latest: {latest}); updater output is above");
            }
            let from = before.version.as_deref().unwrap_or("?");
            println!("✓ {} upgraded to {now} (previously {from})", tool.name());
        }
    }
    Ok(())
}

///
async fn upgrade_minimax(before: &Status, env: &Env) -> Result<()> {
    let Some(path) = &before.path else {
        bail!("MiniMax Code is not installed; run texo agent-tools install minimax first");
    };
    let binary = Path::new(path);
    let Some(root) = crate::minimax_upgrade::install_root(binary) else {
        bail!("MiniMax Code is installed at {path}, which is not the official versioned layout");
    };
    let install = match crate::minimax_upgrade::detect(&root) {
        Ok(install) => install,
        Err(error) => {
            println!("  (not the official versioned layout: {error:#})");
            let command = format!("{} update", shell_quote(&binary.display().to_string()));
            println!("$ {command}");
            let code = run_streaming(&command, env).await?;
            let after = inspect(Tool::MiniMax, &Env::capture().await, None, false).await;
            if code != 0 {
                bail!("`{command}` exited with code {code}");
            }
            if after.version == before.version {
                bail!(
                    "MiniMax Code update did not change the version (still {}); {} needs an interactive terminal — run it there",
                    before.version.as_deref().unwrap_or("?"),
                    command
                );
            }
            println!("✓ MiniMax Code upgraded to {}", after.version.as_deref().unwrap_or("?"));
            return Ok(());
        }
    };
    let Some(latest) = before.latest.clone() else {
        bail!("Cannot determine the latest MiniMax Code version");
    };
    println!("$ staging MiniMax Code {latest} into {}", install.releases_dir().display());
    let ctx = crate::minimax_upgrade::RunContext { login_path: env.path(), home: env.home() };
    let outcome = crate::minimax_upgrade::upgrade(&install, &latest, &ctx).await?;
    let after = inspect(Tool::MiniMax, &Env::capture().await, None, false).await;
    let now = after.version.as_deref().unwrap_or("?");
    if now != latest {
        bail!("MiniMax Code upgrade finished, but version is still {now} (latest: {latest})");
    }
    println!("✓ MiniMax Code upgraded to {now} (previously {})", before.version.as_deref().unwrap_or("?"));
    println!("  Activated release: {}/releases/{} (MiniMax Code {})", install.root.display(), outcome.release, outcome.version);
    if let Some(previous) = &outcome.previous {
        println!("  The previous release is kept at {}/releases/{previous} for rollback", install.root.display());
    }
    Ok(())
}

///
async fn run_streaming(command: &str, env: &Env) -> Result<i32> {
    let mut child = tokio::process::Command::new("/bin/sh")
        .arg("-c")
        .arg(format!("exec 2>&1\n{command}"))
        .env_clear()
        .envs(env.vars.iter().map(|(k, v)| (k.as_str(), v.as_str())))
        .env("NONINTERACTIVE", "1")
        .env("CODEX_NON_INTERACTIVE", "1")
        .env("NO_COLOR", "1")
        .env("TERM", "dumb")
        .env("HOMEBREW_NO_ENV_HINTS", "1")
        .current_dir(env.home().unwrap_or_else(|| PathBuf::from("/")))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .context("Failed to start /bin/sh")?;
    let stdout = child.stdout.take().context("Cannot obtain output")?;
    let mut relay = tokio::spawn(async move {
        let mut reader = BufReader::new(stdout);
        let mut chunk = Vec::new();
        while reader.read_until(b'\n', &mut chunk).await.unwrap_or(0) > 0 {
            for line in strip_ansi(&String::from_utf8_lossy(&chunk)).split(['\r', '\n']) {
                let line = line.trim_end();
                if !line.trim().is_empty() {
                    println!("{line}");
                }
            }
            chunk.clear();
        }
    });
    let finished = tokio::time::timeout(Duration::from_secs(20 * 60), child.wait()).await;
    let _ = tokio::time::timeout(Duration::from_millis(500), &mut relay).await;
    relay.abort();
    match finished {
        Ok(status) => Ok(status.context("Failed to wait for command exit")?.code().unwrap_or(-1)),
        Err(_) => {
            let _ = child.start_kill();
            bail!("Command stopped after exceeding 20 minutes")
        }
    }
}

fn strip_ansi(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        if c != '\u{1b}' {
            out.push(c);
            continue;
        }
        match chars.next() {
            Some('[') => {
                for c in chars.by_ref() {
                    if c.is_ascii_alphabetic() || c == '~' {
                        break;
                    }
                }
            }
            Some(']') => {
                while let Some(c) = chars.next() {
                    if c == '\u{7}' || (c == '\u{1b}' && chars.next_if_eq(&'\\').is_some()) {
                        break;
                    }
                }
            }
            _ => {}
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn versions_are_read_out_of_each_tools_own_wording() {
        assert_eq!(version_in("2.1.280 (Claude Code)\n").as_deref(), Some("2.1.280"));
        assert_eq!(version_in("codex-cli 0.155.1\n").as_deref(), Some("0.155.1"));
        assert_eq!(version_in("1.18.31\n").as_deref(), Some("1.18.31"));
        assert_eq!(version_in("opencode v1.2.3").as_deref(), Some("1.2.3"));
        assert_eq!(version_in("opencode v2.0.30\n").as_deref(), Some("2.0.30"));
        assert_eq!(version_in("command not found"), None);
        assert_eq!(clean_tag("rust-v0.156.1"), "0.156.1");
        assert_eq!(clean_tag("v1.18.32"), "1.18.32");
    }

    #[test]
    fn minimax_uses_the_official_launcher_and_update_channel() {
        let tool = Tool::parse("mcode").unwrap();
        assert_eq!(tool.id(), "minimax");
        assert_eq!(tool.bin(), "mcode");
        assert_eq!(tool.npm_package(), "@minimax-ai/code");
        let binary = Path::new("/home/test/.minimax-code/bin/mcode");
        assert_eq!(method_of(tool, binary), Method::Native);
        assert_eq!(upgrade_command(tool, &Method::Native, binary), "texo agent-tools upgrade minimax");
        assert_eq!(
            crate::minimax_upgrade::install_root(binary),
            Some(PathBuf::from("/home/test/.minimax-code"))
        );
    }

    #[test]
    fn antigravity_uses_the_official_binary_and_updater() {
        assert_eq!(Tool::parse("agy"), Some(Tool::Antigravity));
        assert_eq!(Tool::Antigravity.bin(), "agy");
        assert_eq!(Tool::Antigravity.override_var(), "TEXO_ANTIGRAVITY_BIN");
        assert_eq!(method_of(Tool::Antigravity, Path::new("/h/.local/bin/agy")), Method::Native);
        assert_eq!(upgrade_command(Tool::Antigravity, &Method::Native, Path::new("/h/.local/bin/agy")), "'/h/.local/bin/agy' update");
        assert_eq!(version_in("1.5.6\n").as_deref(), Some("1.5.6"));
    }

    #[test]
    fn install_script_rejects_empty_or_failed_downloads() {
        let script = Tool::Antigravity.install_script().expect("antigravity install script");
        assert!(script.contains("set -eu"));
        assert!(script.contains("Downloaded installer script is empty"));
        assert!(script.contains("| bash"));
    }

    #[test]
    fn newer_compares_numbers_not_strings() {
        assert!(is_newer("2.1.281", "2.1.280"));
        assert!(is_newer("0.156.1", "0.155.10"));
        assert!(is_newer("1.10.0", "1.9.9"));
        assert!(!is_newer("1.18.30", "1.18.31"), "core 的 formula 比 tap 装的还旧，不算新版");
        assert!(!is_newer("2.1.280", "2.1.280"));
        assert!(is_newer("0.156.0", "0.156.0-alpha.2"), "正式版比同号的预发布新");
        assert!(!is_newer("0.156.0-alpha.3", "0.156.0"));
        assert!(!is_newer("garbage", "1.0.0"), "认不出的不催");
    }

    #[test]
    fn the_install_method_comes_from_the_real_path() {
        let m = |tool, path: &str| method_of(tool, Path::new(path));
        assert_eq!(
            m(Tool::Claude, "/opt/homebrew/Caskroom/claude-code@latest/2.1.280/claude"),
            Method::Cask("claude-code@latest".into())
        );
        assert_eq!(
            m(Tool::Codex, "/Users/u/.nvm/versions/node/v22.19.0/lib/node_modules/@openai/codex/bin/codex.js"),
            Method::Npm
        );
        assert_eq!(m(Tool::Codex, "/Users/u/.bun/install/global/node_modules/@openai/codex/bin/codex.js"), Method::Bun);
        assert_eq!(
            m(Tool::Codex, "/Users/u/.codex/packages/standalone/releases/0.155.1-aarch64-apple-darwin/bin/codex"),
            Method::Native
        );
        assert_eq!(m(Tool::Claude, "/Users/u/.local/share/claude/versions/2.1.280"), Method::Native);
        assert_eq!(m(Tool::OpenCode, "/Users/u/.opencode/bin/opencode"), Method::Native);
        assert_eq!(m(Tool::Kimi, "/Users/u/.kimi-code/bin/kimi"), Method::Native);
        assert_eq!(Tool::parse("kimi-code"), Some(Tool::Kimi));
        assert_eq!(Tool::Kimi.override_var(), "TEXO_KIMI_BIN");
        assert_eq!(upgrade_command(Tool::Kimi, &Method::Native, Path::new("/x/kimi")), "'/x/kimi' upgrade --yes");
        assert_eq!(m(Tool::Claude, "/usr/bin/claude"), Method::Unknown);
    }

    #[test]
    fn a_tap_formula_is_upgraded_by_its_full_name() {
        let dir = tempfile::tempdir().unwrap();
        let keg = dir.path().join("Cellar/opencode/1.18.31");
        std::fs::create_dir_all(keg.join("bin")).unwrap();
        std::fs::write(keg.join("INSTALL_RECEIPT.json"), r#"{"source":{"tap":"anomalyco/tap"}}"#).unwrap();
        let binary = keg.join("bin/opencode");
        assert_eq!(
            method_of(Tool::OpenCode, &binary),
            Method::Formula("anomalyco/tap/opencode".into())
        );
        std::fs::write(keg.join("INSTALL_RECEIPT.json"), r#"{"source":{"tap":"homebrew/core"}}"#).unwrap();
        assert_eq!(method_of(Tool::OpenCode, &binary), Method::Formula("opencode".into()));
        std::fs::remove_file(keg.join("INSTALL_RECEIPT.json")).unwrap();
        assert_eq!(method_of(Tool::OpenCode, &binary), Method::Formula("opencode".into()));
    }

    #[test]
    fn brew_installs_are_upgraded_with_brew_and_the_rest_by_themselves() {
        let path = Path::new("/opt/homebrew/bin/claude");
        assert_eq!(
            upgrade_command(Tool::Claude, &Method::Cask("claude-code@latest".into()), path),
            "brew upgrade --cask claude-code@latest"
        );
        assert_eq!(
            upgrade_command(Tool::OpenCode, &Method::Formula("anomalyco/tap/opencode".into()), path),
            "brew upgrade anomalyco/tap/opencode"
        );
        assert_eq!(
            upgrade_command(Tool::Codex, &Method::Native, Path::new("/Users/o'neil/.local/bin/codex")),
            r"'/Users/o'\''neil/.local/bin/codex' update"
        );
        assert_eq!(upgrade_command(Tool::OpenCode, &Method::Npm, Path::new("/x/opencode")), "'/x/opencode' upgrade");
    }

    #[test]
    fn a_name_that_would_break_the_shell_is_not_taken_as_a_cask() {
        assert_eq!(segment_after("/x/Caskroom/claude-code@latest/1/claude", "/Caskroom/"), Some("claude-code@latest"));
        assert_eq!(segment_after("/x/Caskroom/a;rm -rf ~/1/claude", "/Caskroom/"), None);
    }

    #[test]
    fn the_official_install_dirs_are_found_even_off_the_path() {
        let name = "texo-agent-tools-test";
        let home = tempfile::tempdir().unwrap();
        let bin = home.path().join(".local/bin");
        std::fs::create_dir_all(&bin).unwrap();
        let tool = bin.join(name);
        std::fs::write(&tool, "#!/bin/sh\n").unwrap();
        let minimal = OsString::from("/usr/bin:/bin:/usr/sbin:/sbin");
        assert_eq!(locate(name, Some(&minimal), Some(home.path())), None, "还没给执行位");
        std::fs::set_permissions(&tool, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        assert_eq!(locate(name, Some(&minimal), Some(home.path())), Some((tool.clone(), false)));
        let on_path = OsString::from(bin.as_os_str());
        assert_eq!(locate(name, Some(&on_path), Some(home.path())), Some((tool.clone(), true)));
        // Kimi's standalone installer uses a separate directory, absent from GUI PATHs.
        let kimi_bin = home.path().join(".kimi-code/bin");
        std::fs::create_dir_all(&kimi_bin).unwrap();
        let kimi = kimi_bin.join(name);
        std::fs::rename(&tool, &kimi).unwrap();
        assert_eq!(locate(name, Some(&minimal), Some(home.path())), Some((kimi, false)));
    }

    #[test]
    fn the_login_environment_starts_after_the_marker() {
        let mut out = b"welcome\n".to_vec();
        out.extend_from_slice(MARKER);
        out.extend_from_slice(b"PATH=/opt/homebrew/bin:/bin\0https_proxy=http://127.0.0.1:7897\0");
        let vars = parse_env(&out).unwrap();
        assert_eq!(vars[0], ("PATH".into(), "/opt/homebrew/bin:/bin".into()));
        assert_eq!(vars.len(), 2);
        assert!(parse_env(b"PATH=/bin\0").is_none(), "没有标记的不认");
    }

    #[test]
    fn progress_bars_and_colors_come_out_as_plain_lines() {
        assert_eq!(strip_ansi("\u{1b}[32m✓\u{1b}[0m done"), "✓ done");
        assert_eq!(strip_ansi("\u{1b}]0;title\u{7}hi"), "hi");
        assert_eq!(strip_ansi("\u{1b}[2K\u{1b}[1Gloading"), "loading");
    }

    #[tokio::test]
    async fn a_command_is_relayed_line_by_line_and_its_exit_code_kept() {
        let env = Env {
            vars: vec![("PATH".into(), "/usr/bin:/bin".into()), ("HOME".into(), "/tmp".into())],
        };
        assert_eq!(run_streaming("printf 'a\\rb\\n'; echo oops >&2; exit 3", &env).await.unwrap(), 3);
        assert_eq!(run_streaming("true", &env).await.unwrap(), 0);
    }

    #[tokio::test]
    async fn a_daemon_holding_the_pipe_does_not_keep_the_command_running() {
        let env = Env {
            vars: vec![("PATH".into(), "/usr/bin:/bin".into()), ("HOME".into(), "/tmp".into())],
        };
        let started = std::time::Instant::now();
        assert_eq!(run_streaming("sleep 30 & echo installed", &env).await.unwrap(), 0);
        assert!(started.elapsed() < Duration::from_secs(5), "等了 {:?}", started.elapsed());
    }

    #[test]
    fn claude_auth_mode_distinguishes_oauth_and_api_overrides() {
        let dir = tempfile::tempdir().unwrap();
        let config = dir.path().join(".claude");
        let meta = dir.path().join(".claude.json");
        std::fs::create_dir_all(&config).unwrap();
        let base_env = Env { vars: vec![("HOME".into(), dir.path().display().to_string())] };

        assert_eq!(detect_claude_auth_mode_at(&base_env, &config, &meta), "unknown");

        std::fs::write(&meta, r#"{"oauthAccount":{"accountUuid":"acc-1"}}"#).unwrap();
        assert_eq!(detect_claude_auth_mode_at(&base_env, &config, &meta), "oauth");

        // Disabled flag must not mask OAuth.
        std::fs::write(config.join("settings.json"), r#"{"env":{"CLAUDE_CODE_USE_VERTEX":"0"}}"#).unwrap();
        assert_eq!(detect_claude_auth_mode_at(&base_env, &config, &meta), "oauth");

        // Explicit API/Cloud overrides take precedence over OAuth metadata.
        let api_env = Env {
            vars: vec![
                ("HOME".into(), dir.path().display().to_string()),
                ("ANTHROPIC_API_KEY".into(), "sk-ant-test".into()),
            ],
        };
        assert_eq!(detect_claude_auth_mode_at(&api_env, &config, &meta), "api_key");

        std::fs::write(config.join("settings.json"), r#"{"env":{"CLAUDE_CODE_USE_BEDROCK":"1"}}"#).unwrap();
        assert_eq!(detect_claude_auth_mode_at(&base_env, &config, &meta), "bedrock");

        std::fs::write(config.join("settings.json"), r#"{"apiKeyHelper":"/usr/local/bin/helper"}"#).unwrap();
        assert_eq!(detect_claude_auth_mode_at(&base_env, &config, &meta), "api_key");
    }
}
