//! Scriptable sessions for a supervising agent. No terminal key injection,
//! credential copying, approval automation or model-dependent task heuristics.
use anyhow::{Context, Result, bail, ensure};
use clap::{Args, Subcommand, ValueEnum};
use texo_proto::{
    SessionKind,
    agent_session::{Action, MODEL_CONTROL_FEATURE, QUOTA_OVERRIDE_FEATURE},
    broker::{Request, Response},
};
use serde_json::{Value, json};
use std::path::PathBuf;

#[derive(Clone, Copy, Default, PartialEq, Eq, ValueEnum)]
pub enum Agent {
    #[default]
    TexoAgent,
    Codex,
    Claude,
    #[value(alias = "agy")]
    Antigravity,
    Opencode,
    Deepseek,
    Kimi,
    #[value(alias = "mcode")]
    Minimax,
    Grok,
}

/// How the spawned runtime is presented. `tui` keeps the agent's official
/// terminal UI as the surface (attach with `texo attach`), bridged so Core can
/// still deliver tasks, team mail and follow-ups. Only Claude has such a bridge.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, clap::ValueEnum)]
pub enum View {
    #[default]
    Panel,
    Tui,
}

impl Agent {
    pub(crate) fn provider_id(self) -> &'static str {
        match self {
            Self::TexoAgent => "texo-agent",
            Self::Codex => "codex",
            Self::Claude => "claude",
            Self::Antigravity => "antigravity",
            Self::Opencode => "opencode",
            Self::Deepseek => "deepseek",
            Self::Kimi => "kimi",
            Self::Minimax => "minimax",
            Self::Grok => "grok",
        }
    }

    fn app_subcommand(self) -> Option<&'static str> {
        match self {
            Self::TexoAgent => None,
            Self::Codex => Some("codex-app"),
            Self::Claude => Some("claude-app"),
            Self::Antigravity => Some("antigravity-app"),
            Self::Opencode => Some("opencode-app"),
            Self::Deepseek => Some("deepseek-app"),
            Self::Kimi => Some("kimi-app"),
            Self::Minimax => Some("minimax-app"),
            Self::Grok => Some("grok-app"),
        }
    }
}

#[derive(Args, Default)]
pub struct Spawn {
    /// Parent session ID; defaults only to the local TEXO_SESSION
    #[arg(long, conflicts_with = "detached")]
    parent: Option<String>,
    /// Create an independent top-level task without a parent session
    #[arg(long)]
    detached: bool,
    /// Keep only the parent relationship without registering automatic follow-up
    #[arg(long)]
    no_follow: bool,
    /// Start with the runtime's restrictive planning mode; lead reviews before implementation.
    #[arg(long)]
    require_plan_approval: bool,
    #[arg(long, value_enum, default_value = "texo-agent")]
    agent: Agent,
    /// Session view: panel (default) or official `tui` (currently Claude only; open with `texo attach`)
    #[arg(long, value_enum, default_value = "panel")]
    view: View,
    /// Fix the Agent and automatically select a registered machine using current capabilities and quota; keep the existing creation method
    #[arg(long)]
    auto_router: bool,
    /// JSON ordered provider/model fallback policy
    #[arg(long, requires="auto_router")]
    router_policy: Option<PathBuf>,
    /// Per-machine task directory for automatic routing; repeat MACHINE=/absolute/task/path
    #[arg(long="route-cwd", requires="auto_router")]
    route_cwds: Vec<String>,
    /// Minimum percentage to reserve in each quota window; affects automatic routing admission only
    #[arg(long, requires="auto_router", default_value_t=20, value_parser=clap::value_parser!(u8).range(1..=100))]
    min_remaining_percent: u8,
    /// Independent task directory on the execution machine; does not copy source or share build caches
    #[arg(long)]
    cwd: PathBuf,
    #[arg(long)]
    title: String,
    #[command(flatten)]
    isolation: crate::cleanup::IsolationOptions,
    #[command(flatten)]
    creation: crate::CreationOptions,
    /// texo-agent configuration file on the execution machine
    #[arg(long)]
    config: Option<PathBuf>,
    /// Provider for a saved endpoint; also provide --base-url and --model
    #[arg(long, requires_all = ["base_url", "model"])]
    provider: Option<String>,
    #[arg(long, requires_all = ["provider", "model"])]
    base_url: Option<String>,
    #[arg(long)]
    model: Option<String>,
    /// Codex reasoning effort, validated against the runtime catalog
    #[arg(long, requires = "model")]
    effort: Option<String>,
    /// Bypass the local 60% Claude quota stop-line for this explicitly user-authorized request (not valid with --auto-router)
    #[arg(long, conflicts_with = "auto_router")]
    allow_quota_override: bool,
    /// Permission mode for this session only, applied and confirmed before the first task is sent.
    /// All panel Agents accept cross-Agent `full-access` (Codex: read-only | auto | full-access;
    /// Claude: default | acceptEdits | plan | auto | dontAsk | bypassPermissions;
    /// Texo Agent: read-only | plan | default | accept-edits | auto | full-access;
    /// Grok / Antigravity / Kimi / MiniMax / OpenCode / DeepSeek use their runtime catalog + full-access).
    /// The Agent's remembered default is not changed
    #[arg(long, conflicts_with = "require_plan_approval")]
    permission_mode: Option<String>,
    #[command(flatten)]
    prompt: Prompt,
}

#[derive(Args, Default)]
pub struct Prompt {
    /// Expected final response type, read by session result --returns
    #[arg(long, value_enum)]
    returns: Option<crate::session_result::ReturnType>,
    #[arg(long, conflicts_with = "prompt_file")]
    prompt: Option<String>,
    /// Read the task from a local UTF-8 file to avoid shell quoting and newline escaping
    #[arg(long)]
    prompt_file: Option<PathBuf>,
}
impl Prompt {
    fn read(&self) -> Result<Option<String>> {
        let prompt = if let Some(path) = &self.prompt_file {
            use std::io::Read;
            let mut text = String::new();
            std::fs::File::open(path)?
                .take(128 * 1024 + 1)
                .read_to_string(&mut text)
                .context("Failed to read task file")?;
            ensure!(text.len() <= 128 * 1024, "Task file exceeds 128 KiB");
            Some(text)
        } else {
            self.prompt.clone()
        };
        match self.returns {
            Some(kind) => {
                let mut text = prompt.filter(|text| !text.trim().is_empty()).context("--returns requires a task body")?;
                text.push_str("\n\nFinal answer format: ");
                text.push_str(kind.instruction());
                Ok(Some(text))
            }
            None => Ok(prompt),
        }
    }
}

#[derive(Subcommand)]
pub enum ModelAction {
    /// Show a session's model, effort and catalog
    Show { id: String },
    /// Change settings for the session's next turn; retain current values for omitted fields
    Set {
        id: String,
        #[arg(long, required_unless_present = "effort")]
        model: Option<String>,
        #[arg(long, required_unless_present = "model")]
        effort: Option<String>,
    },
}

#[derive(Args)]
pub struct Send {
    id: String,
    /// Retries of the same task must use the same ID and body; do not replay when the outcome is unknown
    #[arg(long)]
    request_id: String,
    /// Bypass the local 60% Claude quota stop-line for this explicitly user-authorized request
    #[arg(long)]
    allow_quota_override: bool,
    /// Switch this session's permission mode and confirm it before delivering the task, so it applies from this turn.
    /// Refused while a task is still running. The Agent's remembered default is not changed
    #[arg(long)]
    permission_mode: Option<String>,
    #[command(flatten)]
    prompt: Prompt,
}

#[derive(Subcommand)]
pub enum PermissionAction {
    /// Show the session's confirmed permission mode and, for Codex/Claude, the accepted modes
    Show { id: String },
    /// Switch this session's permission mode from its next turn; refused while a task is running.
    /// The Agent's remembered default is not changed
    Set { id: String, mode: String },
}

#[derive(Args)]
pub struct Read {
    id: String,
    #[arg(long)]
    request_id: Option<String>,
}

#[derive(Args)]
pub struct Wait {
    #[command(flatten)]
    read: Read,
    /// Wait for a bounded period; preserve the session on timeout without cancelling or resending
    #[arg(long, default_value_t = 30, value_parser = clap::value_parser!(u64).range(1..=60))]
    timeout: u64,
}

pub(crate) async fn control(at: Option<&str>, id: &str, action: Action) -> Result<Value> {
    let mut client = crate::broker(at).await?;
    if matches!(&action, Action::ReadModel | Action::SetModel { .. }) {
        ensure!(supports_feature(&mut client, MODEL_CONTROL_FEATURE).await?,
            "Target Core does not support session model; no settings were submitted. Upgrade Core");
    }
    if matches!(
        &action,
        Action::Send {
            allow_quota_override: true,
            ..
        } | Action::SendWithModel {
            allow_quota_override: true,
            ..
        }
    ) {
        ensure!(
            supports_feature(&mut client, QUOTA_OVERRIDE_FEATURE).await?,
            "Target Core does not support --allow-quota-override; task not sent. Upgrade Core on the execution machine"
        );
    }
    let session = crate::resolve(&mut client, id).await?;
    control_session(&mut client, session, action).await
}

pub(crate) async fn control_session(
    client: &mut crate::Client,
    session: texo_proto::SessionId,
    action: Action,
) -> Result<Value> {
    match client
        .request(Request::AgentSession {
            session,
            control: action,
        })
        .await?
    {
        Response::AgentSession { result } => Ok(result),
        _ => bail!("Broker does not support session task control; terminal keystroke injection was not used as a fallback"),
    }
}

async fn supports_feature(client: &mut crate::Client, feature: &str) -> Result<bool> {
    let Response::Hello { features, .. } = client.request(Request::Hello).await? else {
        bail!("Unable to verify target Core capabilities");
    };
    Ok(features.iter().any(|item| item == feature))
}

/// Resolves a sibling binary on the execution machine next to the broker's own `exe`
/// (e.g. `/Applications/Texo-Dev.app/Contents/MacOS/texo`), falling back to bare `name`
/// only when `exe` has no parent directory.
fn remote_sibling_binary(exe: Option<&str>, name: &str) -> String {
    match exe.and_then(|p| p.rsplit_once('/')) {
        Some((dir, _)) if !dir.is_empty() => format!("{dir}/{name}"),
        _ => name.into(),
    }
}

pub async fn model(at: Option<&str>, command: ModelAction) -> Result<()> {
    let (id, action) = match command {
        ModelAction::Show { id } => (id, Action::ReadModel),
        ModelAction::Set { id, model, effort } => (id, Action::SetModel { model, effort }),
    };
    let setting = matches!(&action, Action::SetModel { .. });
    let result = control(at, &id, action).await?;
    let applied = result["status"] == "applied";
    output(result);
    ensure!(!setting || applied, "Model settings are unconfirmed; check the JSON status and verify with session model show");
    Ok(())
}

fn output(result: Value) {
    println!("{}", json!({"version":1,"result":result}));
}

#[derive(Subcommand)]
pub enum Supervision {
    Follow { parent: String, child: String, #[arg(long)] child_remote: Option<String> },
    Status { parent: String },
    Pause { parent: String },
    Resume { parent: String, #[arg(long, default_value_t=0, hide=true)] max_wakes: u32 },
    Acknowledge { parent: String, child: String, #[arg(long)] child_remote: Option<String>, #[arg(long)] sequence: u64, #[arg(long)] status: String },
}

async fn supervise(at: Option<&str>, action: texo_proto::supervision::Action) -> Result<Value> {
    let mut client=crate::broker(at).await?;
    match client.request(Request::SessionSupervision {control:action}).await? {
        Response::SessionSupervision {result}=>Ok(result),
        _=>bail!("Core does not support persistent follow-up; upgrade Core on the parent session's machine"),
    }
}

pub async fn supervision(at: Option<&str>, action: Supervision) -> Result<()> {
    use texo_proto::supervision::{Action as A,Child};
    let requested=match &action {Supervision::Follow{parent,..}|Supervision::Status{parent}|Supervision::Pause{parent}|Supervision::Resume{parent,..}|Supervision::Acknowledge{parent,..}=>parent};
    let mut client=crate::broker(at).await?;
    let parent=crate::resolve(&mut client,requested).await?;
    let action=match action {
        Supervision::Status{..}=>A::Status{parent},
        Supervision::Pause{..}=>A::Pause{parent},
        Supervision::Resume{max_wakes,..}=>A::Resume{parent,max_wakes},
        Supervision::Follow{child,child_remote,..}=>A::Follow{parent,child:Child{session:texo_proto::SessionId::from_raw(child),remote:child_remote}},
        Supervision::Acknowledge{child,child_remote,sequence,status,..}=>A::Acknowledge{parent,child:Child{session:texo_proto::SessionId::from_raw(child),remote:child_remote},sequence,status},
    };
    output(supervise(at,action).await?);Ok(())
}

struct Spawned { value: Value, session: String }
#[derive(Args)]
pub struct Call {
    /// Output the same versioned result envelope as session result --json.
    #[arg(long)]
    json: bool,
    /// Task for the Agent; boolean mode returns true/false based on task completion
    task: String,
    #[arg(long, value_enum, default_value = "bool")]
    returns: crate::session_result::ReturnType,
    /// Local calls default to the current directory; remote calls require an explicit execution directory
    #[arg(long)]
    cwd: Option<PathBuf>,
    /// Defaults to the local TEXO_SESSION
    #[arg(long)]
    parent: Option<String>,
    #[arg(long, value_enum, default_value = "antigravity")]
    agent: Agent,
    /// texo-agent runtime configuration
    #[arg(long)]
    config: Option<PathBuf>,
    /// Maximum seconds to wait for a result; preserve the original task on timeout
    #[arg(long, default_value_t = 1800, value_parser = clap::value_parser!(u64).range(1..=86400))]
    timeout: u64,
    /// Permission mode for this call's session only; same values as session spawn --permission-mode
    #[arg(long)]
    permission_mode: Option<String>,
    /// Keep the call's child session after it returns; by default a finished call releases (archives) it with its paths kept
    #[arg(long)]
    keep: bool,
    #[command(flatten)]
    creation: crate::CreationOptions,
}

pub async fn call(at: Option<&str>, mut call: Call) -> Result<()> {
    use crate::session_result::{self, ReturnType};
    let keep = call.keep;
    let cwd = match (at, call.cwd) {
        (_, Some(path)) => path,
        (None, None) => std::env::current_dir()?,
        (Some(_), None) => bail!("Remote calls require --cwd to specify a directory on the execution machine"),
    };
    ensure!(!call.task.trim().is_empty(), "Task body must not be empty");
    let request_id = call.creation.request_id.get_or_insert_with(|| {
        texo_proto::creation::Intent::new(None, None).request_id
    }).clone();
    let mut task = call.task;
    if matches!(call.returns, ReturnType::Bool) {
        task.push_str("\nReturn true if you completed the requested work, false if you could not complete it.");
    }
    let args = Spawn {
        cwd,
        parent: call.parent,
        title: "Run script task".into(),
        no_follow: true,
        agent: call.agent,
        config: call.config,
        permission_mode: call.permission_mode,
        creation: call.creation,
        prompt: Prompt { returns: Some(call.returns), prompt: Some(task), prompt_file: None },
        ..Spawn::default()
    };
    eprintln!("[session call] request_id={request_id}");
    let spawned = spawn_direct(at, args, None).await?;
    let release = (!keep).then_some(spawned.session.as_str());
    session_result::after_call(at, request_id, call.returns, call.timeout, spawned.value, call.json, release).await
}

pub async fn spawn(at: Option<&str>, mut args: Spawn) -> Result<()> {
    ensure!(args.effort.is_none() || args.agent == Agent::Codex, "--effort currently supports Codex only");
    ensure!(args.effort.as_ref().is_none_or(|effort| !effort.trim().is_empty() && effort.len() <= 128)
        && (args.effort.is_none() || args.model.as_ref().is_some_and(|model| !model.trim().is_empty() && model.len() <= 128)),
        "Model and reasoning effort must be nonempty values of 1–128 bytes");
    ensure!(
        !args.allow_quota_override || !args.auto_router,
        "--allow-quota-override cannot be combined with --auto-router; automatic routing always enforces quota gates"
    );
    if let Some(mode) = args.permission_mode.as_deref() {
        ensure!(args.router_policy.is_none(),
            "--permission-mode cannot be combined with --router-policy, which may choose another Agent; nothing was created");
        args.permission_mode = Some(resolve_permission_mode(args.agent.provider_id(), mode)?);
    }
    if !args.auto_router {
        let result=spawn_direct(at,args,None).await?;
        output(result.value);
        return Ok(());
    }
    ensure!(at.is_none(), "--auto-router conflicts with --remote; the resource pool selects the machine");
    ensure!(args.view == View::Panel, "--view tui does not yet support --auto-router");
    let policy = args.router_policy.as_deref().map(crate::agent_router::Policy::read).transpose()?;
    ensure!(policy.is_none() || (args.config.is_none() && args.provider.is_none() && args.base_url.is_none() && args.model.is_none() && args.effort.is_none()), "The policy file controls Agent/model selection; do not combine it with execution configuration or --model/--effort");
    ensure!(!args.detached,"Automatic routing requires a real parent session; provide --parent or invoke from a texo session");
    ensure!(args.cwd.is_absolute() && !args.title.trim().is_empty(),"An absolute task directory and a nonempty title are required");
    ensure!(args.config.is_none() && args.provider.is_none() && args.base_url.is_none(),"Automatic routing uses configuration saved on the execution machine; provider configuration is not transferred");
    let mut local=tokio::time::timeout(std::time::Duration::from_secs(10),crate::broker(None)).await.context("Local Core verification timed out; nothing was created")??;
    let parent=args.parent.clone().or_else(||std::env::var("TEXO_SESSION").ok()).context("Automatic routing requires --parent or a real TEXO_SESSION")?;
    let parent=tokio::time::timeout(std::time::Duration::from_secs(10),crate::resolve(&mut local,parent.strip_prefix("local/").unwrap_or(&parent))).await.context("Parent session verification timed out; nothing was created")??.to_string();
    if args.creation.workspace.is_none() {
        let (workspace,folder)=crate::management::creation_placement(&parent)?;
        args.creation.workspace=Some(workspace);args.creation.folder=folder;
    }
    if args.creation.request_id.is_none() {
        args.creation.request_id=Some(texo_proto::creation::Intent::new(None,None).request_id);
    }
    let request_id=args.creation.request_id.clone().unwrap();
    ensure!(texo_proto::creation::Intent{request_id:request_id.clone(),resource:None,workspace:None,folder:None}.valid(),"--request-id must be a UUID");
    let prompt=args.prompt.read()?;
    // Hash actual prompt bytes, not just its filename. No task text is stored in the pool.
    let mut specification = json!({"agent":args.agent.provider_id(),"parent":parent,
        "cwd":args.cwd,"route_cwds":args.route_cwds,"title":args.title,"workspace":args.creation.workspace,
        "folder":args.creation.folder,"model":args.model,"prompt":prompt,"no_follow":args.no_follow,
        "require_plan_approval":args.require_plan_approval,"minimum":args.min_remaining_percent});
    if let Some(effort) = &args.effort { specification["effort"] = json!(effort); }
    if let Some(mode) = &args.permission_mode { specification["permission_mode"] = json!(mode); }
    if let Some(policy) = &policy { specification["policy"] = serde_json::to_value(policy)?; }
    let fingerprint = crate::agent_router::digest(&serde_json::to_vec(&specification)?);
    eprintln!("[auto-router] request_id={request_id}");
    let saved_route=crate::agent_router::lookup(&request_id,&fingerprint)?;
    let retry=saved_route.is_some();
    let route=if let Some(route)=saved_route {route} else {
        let mut probes=if let Some(policy) = &policy {
            let mut probes = Vec::new();
            for tier in &policy.providers {
                probes.extend(crate::agent_router::refresh_agent(&args.cwd,&args.route_cwds,tier.model.clone(),&tier.agent).await?);
            }
            probes
        } else { crate::agent_router::refresh_agent(&args.cwd,&args.route_cwds,args.model.clone(),args.agent.provider_id()).await? };
        if !args.no_follow {
            for probe in &mut probes {if !probe.supervision {probe.reason=Some("Execution host does not support automatic task follow-up".into());}}
        }
        if let Some(policy) = &policy { crate::agent_router::reserve_policy(&request_id,&fingerprint,&probes,policy)? }
        else { crate::agent_router::reserve(&request_id,&fingerprint,&probes,args.min_remaining_percent as f64)? }
    };
    let minimum = policy.as_ref().and_then(|p| p.providers.iter().find(|t| t.agent == route.agent && t.model == route.model)).map(|t| t.min_remaining_percent).unwrap_or(args.min_remaining_percent as f64);
    tokio::time::timeout(std::time::Duration::from_secs(60),crate::agent_router::verify_route(&route,retry,route.model.clone().or(args.model.clone()),minimum,!args.no_follow,policy.as_ref().and_then(|p| p.providers.iter().find(|t| t.agent == route.agent && t.model == route.model))))
        .await.context("Original machine or creation receipt verification timed out; the original route is preserved")??;
    eprintln!("[auto-router] machine={} cwd={} status={}",route.machine,route.cwd.display(),route.status);
    args.agent = match route.agent.as_str() { "codex" => Agent::Codex, "claude" => Agent::Claude,
        "antigravity" => Agent::Antigravity, "opencode" => Agent::Opencode, "deepseek" => Agent::Deepseek,
        "minimax" => Agent::Minimax, "kimi" => Agent::Kimi, "grok" => Agent::Grok, "texo-agent" => Agent::TexoAgent, _ => bail!("Original route has an invalid Agent") };
    args.model = route.model.clone().or(args.model);
    args.auto_router=false;
    args.cwd=route.cwd.clone();
    args.parent=Some(if route.machine=="local" {parent}else{format!("local/{parent}")});
    // The prompt file is read once before routing, then delivered unchanged.
    args.prompt=Prompt{prompt,prompt_file:None,returns:None};
    let remote=(route.machine!="local").then_some(route.machine.as_str());
    let result=tokio::time::timeout(std::time::Duration::from_secs(60),spawn_direct(remote,args,Some(&route.resource_scope))).await
        .context("Automatic routing creation/delivery timed out and the outcome is unknown; query the original route and creation receipt instead of recreating on another machine")?
        .with_context(||format!("Route is fixed to {}; creation or delivery is unconfirmed. Query texo session resources route {request_id} and the original machine's creation receipt before taking further action; do not recreate on another machine",route.machine))?;
    let route=crate::agent_router::created(route,result.session)?;
    let mut value=result.value;
    if let Some(value)=value.as_object_mut(){value.insert("routing".into(),serde_json::to_value(route)?);}
    output(value);
    Ok(())
}
async fn spawn_direct(at: Option<&str>, args: Spawn, pinned_scope: Option<&str>) -> Result<Spawned> {
    ensure!(args.cwd.is_absolute(), "--cwd must be an absolute path on the execution machine");
    ensure!(!args.title.trim().is_empty(), "Title must not be empty");
    ensure!(
        matches!(args.agent, Agent::TexoAgent) || (args.config.is_none() && args.provider.is_none()),
        "Only texo-agent accepts custom provider or configuration file arguments; use native sign-in and model catalogs for other Agents"
    );
    let permission_mode = if let Some(mode) = args.permission_mode.as_deref() {
        ensure!(args.view == View::Panel,
            "--permission-mode needs a panel session; the TUI bridge cannot switch Claude's permission mode. No session was created");
        Some(resolve_permission_mode(args.agent.provider_id(), mode)?)
    } else {
        None
    };
    if args.view == View::Tui {
        ensure!(args.agent == Agent::Claude, "--view tui currently supports --agent claude only");
        ensure!(!args.require_plan_approval, "TUI sessions do not yet support --require-plan-approval; use a panel session for plan approval");
        ensure!(args.model.is_none() && args.effort.is_none(), "Select the TUI model with /model in Claude; no session was created");
    }
    if let Some(id) = &args.creation.request_id {
        ensure!(
            texo_proto::creation::Intent {
                request_id: id.clone(),
                resource: None,
                workspace: None,
                folder: None,
            }
            .valid(),
            "spawn --request-id must be a UUID; the initial task uses the same UUID"
        );
    }
    let prompt = args.prompt.read()?.map(|mut text|{if !args.detached && !args.no_follow {text.push_str(crate::teams::instructions());}if args.require_plan_approval{text.push_str("\nPlanning is required before implementation. Remain in the restrictive planning mode, submit your plan with `texo team plan --text TEXT`, and wait for the lead response before implementing. Team approval never authorizes a denied tool action.");}text});
    let mut client = crate::broker(at).await?;
    let parent = if args.detached {
        None
    } else {
        let requested = args
            .parent
            .or_else(|| {
                at.is_none()
                    .then(|| std::env::var("TEXO_SESSION").ok())
                    .flatten()
            })
            .context("Provide --parent, or explicitly use --detached to create a top-level task")?;
        Some(if requested.contains('/') {
            ensure!(
                requested.split('/').count() == 2
                    && !requested.starts_with('/')
                    && !requested.ends_with('/'),
                "Parent session must be an ID or machine/ID"
            );
            texo_proto::SessionId::from_raw(requested)
        } else {
            crate::resolve(&mut client, &requested).await?
        })
    };
    let Response::Hello { exe: remote_exe, features, .. } = client.request(Request::Hello).await? else {
        bail!("Unable to verify Core capabilities");
    };
    if parent.is_some() && !args.no_follow {
        ensure!(features.iter().any(|f|f=="session_supervision"),"Execution Core does not support automatic follow-up; no child task was created. Upgrade Core or add --no-follow to keep only the parent relationship");
    }
    if args.allow_quota_override {
        ensure!(
            features.iter().any(|f| f == QUOTA_OVERRIDE_FEATURE),
            "Target Core does not support --allow-quota-override; no session was created. Upgrade Core on the execution machine"
        );
    }
    // Cross-machine following is coordinated by the parent's own Core. The
    // route used below already belongs to that Core; no credentials are copied.
    let local_coordinator = if !args.no_follow {
        if let Some(p)=parent.as_ref().filter(|p|p.as_str().contains('/')) {
            let (machine,id)=p.as_str().split_once('/').unwrap();
            ensure!(at.is_some() && machine=="local", "Cross-machine automatic follow-up must run on the parent session's machine with --parent local/ID; add --no-follow to keep only the parent relationship");
            let mut local=crate::broker(None).await?;
            let id=crate::resolve(&mut local,id).await?;
            supervise(None,texo_proto::supervision::Action::Status{parent:id.clone()}).await
                .context("Parent Core has not confirmed follow-up support; no child task was created")?;
            Some(id)
        } else {None}
    } else {None};
    let executable = match (at, args.agent) {
        (None, Agent::TexoAgent) => {
            let sibling = std::env::current_exe()?
                .parent()
                .context("missing binary directory")?
                .join("texo-agent");
            if sibling.is_file() {
                sibling.display().to_string()
            } else {
                "texo-agent".into()
            }
        }
        (Some(_), Agent::TexoAgent) => remote_sibling_binary(remote_exe.as_deref(), "texo-agent"),
        (None, _) => std::env::current_exe()?.display().to_string(),
        (Some(_), _) => remote_sibling_binary(remote_exe.as_deref(), "texo"),
    };
    let mut command = vec![executable];
    if args.view == View::Tui {
        // Official Claude Code TUI in a private tmux, bridged to the panel protocol.
        command.push("claude-tmux-app".into());
    } else if let Some(subcommand) = args.agent.app_subcommand() {
        command.push(subcommand.into());
    } else {
        command.push("--stdio".into());
        if let Some(path) = args.config {
            command.extend(["--config".into(), path.display().to_string()]);
        }
    }
    let mut creation = args.creation;
    // An explicit parent is the placement source; UI selection is never a fallback.
    if creation.workspace.is_none() && at.is_none() {
        if let Some(parent) = &parent {
            let (workspace, folder) = crate::management::creation_placement(
                parent
                    .as_str()
                    .strip_prefix("local/")
                    .unwrap_or(parent.as_str()),
            )?;
            creation.workspace = Some(workspace);
            creation.folder = folder;
        }
    }
    let model_control = features.iter().any(|feature| feature == MODEL_CONTROL_FEATURE);
    ensure!(args.effort.is_none() || model_control,
        "Target Core does not support spawn --effort; no session was created. Upgrade Core");
    let spawn_fingerprint = model_control.then(|| {
        let mut settings = json!({
            "model":args.model,"effort":args.effort,"provider":args.provider,"base_url":args.base_url,
            "prompt":prompt,"require_plan_approval":args.require_plan_approval,
        });
        if args.view == View::Tui { settings["view"] = json!("tui"); }
        if let Some(mode) = &permission_mode { settings["permission_mode"] = json!(mode); }
        crate::agent_router::digest(settings.to_string().as_bytes())
    });
    let prepared_isolation = crate::cleanup::prepare_if_requested(
        &mut client,
        &args.cwd,
        &args.isolation,
        Some(&args.title),
    )
    .await?;
    let effective_cwd = prepared_isolation
        .as_ref()
        .map(|p| p.path.clone())
        .unwrap_or_else(|| args.cwd.clone());
    let task_parent=parent.clone();
    let coordinator_parent=local_coordinator.clone();
    let request = creation
        .prepare_for_resource(
            &mut client,
            Request::CreateSession {
                kind: SessionKind::AgentStream {
                    command,
                    cwd: effective_cwd,
                    env: if args.no_follow { vec![("TEXO_SESSION_FOLLOW".into(),"off".into())] } else { vec![] },
                    login: true,
                },
                title: Some(args.title),
                parent,
            },
            pinned_scope,
            spawn_fingerprint,
        )
        .await?;
    let Request::CreateSessionOnce { creation, .. } = &request else {
        bail!("missing reliable creation intent");
    };
    if let Some(scope) = pinned_scope {
        ensure!(creation.resource.as_deref() == Some(scope), "Execution host identity changed before creation was sent; the original route is preserved and nothing was created");
    }
    let request_id = creation.request_id.clone();
    let response = client.request(request).await?;
    if let Response::Creation { receipt: Some(receipt), session: None } = &response
        && receipt.status == "failed"
        && let Some(reason) = receipt.error.as_deref()
        && (reason.starts_with("HOST_MEMORY_LOW:") || reason.starts_with("HOST_MEMORY_UNKNOWN:"))
    {
        bail!("{reason}");
    }
    let Response::Session { session } = response else {
        bail!("Creation outcome is unknown; query texo creation {request_id} instead of recreating with a new ID");
    };
    crate::cleanup::attach_after_create(
        &mut client,
        &session.id,
        prepared_isolation.as_ref(),
        &args.isolation,
    )
    .await?;
    let id = session.id.to_string();
    if let Some(parent)=local_coordinator {
        supervise(None,texo_proto::supervision::Action::Follow {parent,child:texo_proto::supervision::Child {session:session.id.clone(),remote:at.map(str::to_owned)}}).await
            .with_context(||format!("Child session {id} was created but follow-up registration is unconfirmed; no task was sent. Follow up using this ID instead of creating a duplicate"))?;
    }

    // Re-running a successful creation must not reconfigure an active task.
    if let Some(text) = &prompt {
        let existing = control(
            at,
            &id,
            Action::Read {
                request_id: Some(request_id.clone()),
            },
        )
        .await
        .with_context(|| format!("Initial task receipt for session {id} is unconfirmed; query the original request {request_id}"))?;
        if existing["status"] != "not_received" {
            ensure!(existing["prompt"] == *text, "The same request ID has a different task body; nothing was sent");
            return Ok(Spawned{value:existing,session:id});
        }
    }
    // Same-provider modes come from the lead's actual runtime projection.
    // Cross-provider strings are never mapped: each runtime retains its own
    // project/managed rules and normal tool approvals.
    // An explicit --permission-mode replaces inheriting the lead's mode.
    if permission_mode.is_none() && !args.no_follow && !args.detached {
        if let Some(parent)=task_parent.as_ref() {
            let (parent_at,parent_id)=if let Some(local)=coordinator_parent.as_ref(){(None,local.as_str())}else{(at,parent.as_str())};
            if !parent_id.contains('/') {
                let lead=control(parent_at,parent_id,Action::Read{request_id:None}).await?;
                let provider=args.agent.provider_id();
                // The TUI bridge cannot switch Claude's permission mode; the member
                // keeps the mode its own Claude settings give it.
                if lead["agent"]==provider && args.view == View::Panel {
                    if let Some(mode)=lead["permission_mode_current"].as_str(){control(at,&id,Action::SelectPermissionMode{mode:mode.into()}).await?;}
                }
            }
        }
    }
    let permission = match &permission_mode {
        Some(mode) => Some(apply_permission_mode(at, &id, mode).await.with_context(|| format!(
            "Session {id} was created but permission mode {mode} was not applied; no task was sent. \
             Retry with texo session permission set {id} MODE, then session send"))?),
        None => None,
    };
    if args.require_plan_approval {
        let parent=coordinator_parent.as_ref().or(task_parent.as_ref()).context("Plan approval needs a team lead")?;
        let parent_at=if coordinator_parent.is_some(){None}else{at};
        let mut coordinator=crate::broker(parent_at).await?;
        let response=coordinator.request(Request::AgentTeam{control:texo_proto::teams::Control{actor:parent.clone(),team:None,request_id:format!("plan-{request_id}"),command:texo_proto::teams::Action::RequirePlanApproval{to:id.clone()}}}).await?;
        ensure!(matches!(response,Response::AgentTeam{..}),"Plan-only setup not confirmed; task was not sent");
    }
    let required_model = args.effort.zip(args.model.clone()).map(|(effort, model)|
        texo_proto::agent_session::RequiredModel { model, effort });
    let selection = if let Some(required) = &required_model {
        let applied = control(at, &id, Action::SetModel {
            model: Some(required.model.clone()), effort: Some(required.effort.clone()),
        })
            .await
            .with_context(|| format!("Session {id} was created but its model is unconfirmed; no task was sent"))?;
        ensure!(applied["status"] == "applied",
            "Session {id} was created but model settings did not take effect ({}); no task was sent. Verify with session model show",
            applied["receipt"]["reason"].as_str().or(applied["reason"].as_str()).unwrap_or("unconfirmed"));
        Some(applied)
    } else if let Some(model) = args.model {
        let action = match (args.provider, args.base_url) {
            (Some(provider), Some(base_url)) => Action::Configure {
                provider,
                base_url,
                model,
            },
            _ => Action::SelectModel { model },
        };
        let applied = control(at, &id, action)
            .await
            .with_context(|| format!("Session {id} was created but its model is unconfirmed; no task was sent"))?;
        ensure!(
            applied["configured"] == true,
            "Model settings outcome for session {id} is unknown; no task was sent"
        );
        None
    } else {
        None
    };
    // A fresh Claude runtime reports its account quota a moment after it starts,
    // and Core refuses unattended Claude tasks until it has seen one. Wait briefly
    // for that first observation instead of failing a spawn that just succeeded.
    // Stale or stop-line quota is a real answer and is left to Core to refuse.
    if args.agent == Agent::Claude && prompt.is_some() && !args.allow_quota_override {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(20);
        loop {
            let read = control(at, &id, Action::Read { request_id: None }).await?;
            let unknown = texo_proto::teams::claude_quota_reason(&read["quota"], texo_proto::now_millis() / 1000)
                == Some("claude_quota_unknown");
            if !unknown || std::time::Instant::now() >= deadline {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(500)).await;
        }
    }
    let mut value = if let Some(text) = prompt {
        let action = match required_model {
            Some(require_model) => Action::SendWithModel {
                request_id,
                text,
                require_model,
                allow_quota_override: args.allow_quota_override,
            },
            None => Action::Send {
                request_id,
                text,
                allow_quota_override: args.allow_quota_override,
            },
        };
        control(at, &id, action).await?
    } else {
        json!({"session":session,"creation_request_id":request_id,"accepted":false})
    };
    if let Some(selection) = selection { value["model_selection"] = selection; }
    if let Some(permission) = permission {
        if value["permission_mode_current"].is_null() {
            value["permission_mode_current"] = permission["mode"].clone();
        }
        value["permission_selection"] = permission;
    }
    if args.view == View::Tui { value["view"] = json!("tui"); }
    Ok(Spawned{value,session:id})
}


pub async fn send(at: Option<&str>, args: Send) -> Result<()> {
    let text = args
        .prompt
        .read()?
        .context("Provide --prompt or --prompt-file")?;
    let mut permission = None;
    if let Some(mode) = &args.permission_mode {
        // A retry of an already reserved request only reads its receipt below;
        // the first attempt applied the mode before reserving it.
        let receipt = control(at, &args.id, Action::Read { request_id: Some(args.request_id.clone()) }).await?;
        if receipt["status"] == "not_received" {
            permission = Some(apply_permission_mode(at, &args.id, mode).await?);
        }
    }
    let mut result = control(
        at,
        &args.id,
        Action::Send {
            request_id: args.request_id,
            text,
            allow_quota_override: args.allow_quota_override,
        },
    )
    .await?;
    if let Some(permission) = permission {
        result["permission_selection"] = permission;
    }
    output(result);
    Ok(())
}

/// Mode tables shipped in this binary. Codex and Claude are validated before a
/// session is created; other panel runtimes validate against their own catalog.
fn known_permission_modes(agent: &str) -> Option<Vec<&'static str>> {
    match agent {
        "codex" => Some(crate::codex_app::permission_mode_ids()),
        "claude" => Some(crate::claude_app::permission_mode_ids()),
        _ => None,
    }
}

/// Canonical runtime permission mode ID for an Agent.
///
/// Accepts the cross-Agent `full-access` alias on Claude (`bypassPermissions`)
/// while keeping each runtime's native IDs unchanged and rejecting unsupported
/// modes without silent downgrade.
fn resolve_permission_mode(agent: &str, mode: &str) -> Result<String> {
    ensure!(
        !mode.is_empty() && mode.len() <= 64 && !mode.chars().any(|c| c.is_whitespace() || c.is_control()),
        "Invalid permission mode {mode:?}; nothing was created, changed or sent"
    );
    let canonical = match (agent, mode) {
        ("claude", "full-access") => "bypassPermissions",
        _ => mode,
    };
    if let Some(modes) = known_permission_modes(agent) {
        ensure!(
            modes.contains(&canonical),
            "{agent} has no permission mode {mode}; available: {}{}. Nothing was created, changed or sent",
            modes.join(", "),
            if agent == "claude" { " (alias: full-access)" } else { "" }
        );
    }
    Ok(canonical.to_string())
}

const PERMISSION_CONFIRM_SECONDS: u64 = 30;

/// Selects a mode for this session only (`remember:false`: the Agent-wide
/// remembered default in `.mode-memory.json` is untouched) and waits until the
/// session's own journal confirms it. Runtimes apply it from their next turn.
async fn apply_permission_mode(at: Option<&str>, id: &str, mode: &str) -> Result<Value> {
    // A just-created runtime publishes its Agent and capabilities a moment
    // after the session exists; judge support only once it has started.
    let started = std::time::Instant::now() + std::time::Duration::from_secs(15);
    let current = loop {
        let read = control(at, id, Action::Read { request_id: None }).await?;
        if read["agent"].is_string() || std::time::Instant::now() >= started {
            break read;
        }
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
    };
    let agent = current["agent"].as_str().unwrap_or("unknown");
    ensure!(
        current["capabilities"].as_array().is_some_and(|caps| caps.iter().any(|c| c == "permission_mode")),
        "Session {id} ({agent}) does not support permission modes; nothing was changed"
    );
    let resolved = resolve_permission_mode(agent, mode)?;
    ensure!(
        current["accepted"] != true || current["finished"] == true,
        "Session {id} is still running a task; permission mode was not changed. Use session wait first"
    );
    control(at, id, Action::SelectPermissionMode { mode: resolved.clone() }).await?;
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(PERMISSION_CONFIRM_SECONDS);
    loop {
        let read = control(at, id, Action::Read { request_id: None }).await?;
        if read["permission_mode_current"] == resolved {
            return Ok(json!({"mode": resolved, "configured": true, "permission_sequence": read["permission_sequence"]}));
        }
        ensure!(
            std::time::Instant::now() < deadline,
            "Permission mode {resolved} is unconfirmed for session {id} (current: {}); check it with session permission show",
            read["permission_mode_current"]
        );
        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
    }
}

pub async fn permission(at: Option<&str>, command: PermissionAction) -> Result<()> {
    match command {
        PermissionAction::Show { id } => {
            let read = control(at, &id, Action::Read { request_id: None }).await?;
            let agent = read["agent"].as_str().unwrap_or_default();
            output(json!({
                "session_id": read["session_id"],
                "agent": read["agent"],
                "supported": read["capabilities"].as_array().is_some_and(|caps| caps.iter().any(|c| c == "permission_mode")),
                "permission_mode_current": read["permission_mode_current"],
                "permission_sequence": read["permission_sequence"],
                "known_modes": known_permission_modes(agent),
            }));
        }
        PermissionAction::Set { id, mode } => {
            let selection = apply_permission_mode(at, &id, &mode).await?;
            output(json!({"session_id": id, "permission_mode_current": selection["mode"], "permission_selection": selection}));
        }
    }
    Ok(())
}
pub async fn read(at: Option<&str>, args: Read) -> Result<()> {
    output(
        control(
            at,
            &args.id,
            Action::Read {
                request_id: args.request_id,
            },
        )
        .await?,
    );
    Ok(())
}
pub async fn wait(at: Option<&str>, args: Wait) -> Result<()> {
    let until = tokio::time::Instant::now() + std::time::Duration::from_secs(args.timeout);
    loop {
        let mut result = control(
            at,
            &args.read.id,
            Action::Read {
                request_id: args.read.request_id.clone(),
            },
        )
        .await?;
        if result["finished"] == true
            || matches!(
                result["status"].as_str(),
                Some("waiting" | "unknown" | "not_received" | "rejected")
            )
        {
            output(result);
            return Ok(());
        }
        if tokio::time::Instant::now() >= until {
            result["timed_out"] = json!(true);
            output(result);
            return Ok(());
        }
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    }
}

pub async fn children(at: Option<&str>, id: Option<String>) -> Result<()> {
    let mut client = crate::broker(at).await?;
    let requested = id
        .or_else(|| std::env::var("TEXO_SESSION").ok())
        .context("Provide the parent session ID")?;
    let target_prefix = format!("{}/", at.unwrap_or("local"));
    let requested = requested.strip_prefix(&target_prefix).unwrap_or(&requested);
    let parent = if requested.contains('/') {
        texo_proto::SessionId::from_raw(requested)
    } else {
        crate::resolve(&mut client, requested).await?
    };
    let qualified = format!("{}{}", target_prefix, parent);
    let Response::Sessions { sessions } = client
        .request(Request::ListSessions {
            include_archived: true,
        })
        .await?
    else {
        bail!("missing session list");
    };
    let children: Vec<_> = sessions
        .into_iter()
        .filter(|s| {
            // A TUI-view helper is part of its session's terminal view, not a child task.
            !s.is_tui_view()
                && s.parent
                    .as_ref()
                    .is_some_and(|p| p == &parent || p.as_str() == qualified)
        })
        .collect();
    output(json!({"parent_session_id":parent,"sessions":children}));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::Parser;

    #[test]
    fn remote_sibling_binary_resolves_beside_broker_exe() {
        assert_eq!(
            remote_sibling_binary(Some("/Applications/Texo-Dev.app/Contents/MacOS/texo"), "texo"),
            "/Applications/Texo-Dev.app/Contents/MacOS/texo"
        );
        assert_eq!(
            remote_sibling_binary(
                Some("/Applications/Texo-Dev.app/Contents/MacOS/texo"),
                "texo-agent"
            ),
            "/Applications/Texo-Dev.app/Contents/MacOS/texo-agent"
        );
        assert_eq!(
            remote_sibling_binary(Some("/root/.texo-core-dev/releases/3524fe77/texo"), "texo"),
            "/root/.texo-core-dev/releases/3524fe77/texo"
        );
        assert_eq!(remote_sibling_binary(None, "texo"), "texo");
        assert_eq!(remote_sibling_binary(Some("texo"), "texo-agent"), "texo-agent");
    }

    #[test]
    fn quota_override_cli_flags_parse_and_conflict_with_auto_router() {
        let cli = crate::Cli::try_parse_from([
            "texo",
            "session",
            "spawn",
            "--cwd",
            "/tmp/work",
            "--title",
            "Authorized task",
            "--detached",
            "--agent",
            "claude",
            "--allow-quota-override",
            "--prompt",
            "hi",
        ])
        .unwrap();
        match cli.command {
            crate::Command::Session {
                action: crate::management::SessionAction::Spawn(spawn),
            } => assert!(spawn.allow_quota_override),
            _ => panic!("expected session spawn command"),
        }

        let default_cli = crate::Cli::try_parse_from([
            "texo",
            "session",
            "spawn",
            "--cwd",
            "/tmp/work",
            "--title",
            "Default task",
            "--detached",
            "--agent",
            "claude",
            "--prompt",
            "hi",
        ])
        .unwrap();
        match default_cli.command {
            crate::Command::Session {
                action: crate::management::SessionAction::Spawn(spawn),
            } => assert!(!spawn.allow_quota_override),
            _ => panic!("expected session spawn command"),
        }

        assert!(
            crate::Cli::try_parse_from([
                "texo",
                "session",
                "spawn",
                "--cwd",
                "/tmp/work",
                "--title",
                "Auto task",
                "--parent",
                "abc123",
                "--auto-router",
                "--allow-quota-override",
                "--prompt",
                "hi",
            ])
            .is_err()
        );

        let send_cli = crate::Cli::try_parse_from([
            "texo",
            "session",
            "send",
            "abc123",
            "--request-id",
            "req1",
            "--allow-quota-override",
            "--prompt",
            "hi",
        ])
        .unwrap();
        match send_cli.command {
            crate::Command::Session {
                action: crate::management::SessionAction::Send(send),
            } => assert!(send.allow_quota_override),
            _ => panic!("expected session send command"),
        }
    }

    #[test]
    fn permission_mode_flags_parse_and_conflict_with_plan_approval() {
        let parse = |args: &[&str]| crate::Cli::try_parse_from(args.iter().copied());
        let spawn = parse(&["texo", "session", "spawn", "--cwd", "/tmp/work", "--title", "t", "--detached",
            "--agent", "codex", "--permission-mode", "full-access", "--prompt", "hi"]).unwrap();
        match spawn.command {
            crate::Command::Session { action: crate::management::SessionAction::Spawn(spawn) } =>
                assert_eq!(spawn.permission_mode.as_deref(), Some("full-access")),
            _ => panic!("expected session spawn"),
        }
        let default = parse(&["texo", "session", "spawn", "--cwd", "/tmp/work", "--title", "t", "--detached",
            "--agent", "codex", "--prompt", "hi"]).unwrap();
        match default.command {
            crate::Command::Session { action: crate::management::SessionAction::Spawn(spawn) } =>
                assert!(spawn.permission_mode.is_none(), "no flag keeps the runtime's own default"),
            _ => panic!("expected session spawn"),
        }
        assert!(parse(&["texo", "session", "spawn", "--cwd", "/tmp/work", "--title", "t", "--parent", "abc",
            "--require-plan-approval", "--permission-mode", "auto", "--prompt", "hi"]).is_err());
        let send = parse(&["texo", "session", "send", "abc123", "--request-id", "r1",
            "--permission-mode", "bypassPermissions", "--prompt", "hi"]).unwrap();
        match send.command {
            crate::Command::Session { action: crate::management::SessionAction::Send(send) } =>
                assert_eq!(send.permission_mode.as_deref(), Some("bypassPermissions")),
            _ => panic!("expected session send"),
        }
        let call = parse(&["texo", "session", "call", "do it", "--agent", "codex", "--permission-mode", "read-only"]).unwrap();
        match call.command {
            crate::Command::Session { action: crate::management::SessionAction::Call(call) } => {
                assert_eq!(call.permission_mode.as_deref(), Some("read-only"));
                assert!(!call.keep, "a finished call releases its child by default");
            }
            _ => panic!("expected session call"),
        }
        let kept = parse(&["texo", "session", "call", "do it", "--keep"]).unwrap();
        match kept.command {
            crate::Command::Session { action: crate::management::SessionAction::Call(call) } =>
                assert!(call.keep, "--keep opts out of the automatic release"),
            _ => panic!("expected session call"),
        }
        let set = parse(&["texo", "session", "permission", "set", "abc123", "full-access"]).unwrap();
        assert!(matches!(set.command, crate::Command::Session {
            action: crate::management::SessionAction::Permission { action: PermissionAction::Set { ref id, ref mode } } }
            if id == "abc123" && mode == "full-access"));
        assert!(matches!(parse(&["texo", "session", "permission", "show", "abc123"]).unwrap().command,
            crate::Command::Session { action: crate::management::SessionAction::Permission { action: PermissionAction::Show { .. } } }));
    }

    #[test]
    fn permission_modes_are_validated_against_runtime_tables_without_downgrade() {
        assert_eq!(known_permission_modes("codex").unwrap(), ["read-only", "auto", "full-access"]);
        assert_eq!(known_permission_modes("claude").unwrap(),
            ["default", "acceptEdits", "plan", "auto", "dontAsk", "bypassPermissions"]);
        for mode in ["read-only", "auto", "full-access"] {
            assert_eq!(resolve_permission_mode("codex", mode).unwrap(), mode);
        }
        for mode in ["default", "acceptEdits", "plan", "auto", "dontAsk", "bypassPermissions"] {
            assert_eq!(resolve_permission_mode("claude", mode).unwrap(), mode);
        }
        // Cross-Agent full-access alias maps to Claude's canonical bypassPermissions.
        assert_eq!(resolve_permission_mode("claude", "full-access").unwrap(), "bypassPermissions");
        // Wrong-Agent modes are rejected with the real list, never mapped to a nearby tier.
        let error = resolve_permission_mode("codex", "bypassPermissions").unwrap_err().to_string();
        assert!(error.contains("read-only, auto, full-access"), "{error}");
        assert!(resolve_permission_mode("codex", "workspace-write").is_err());
        assert!(resolve_permission_mode("codex", "all-access").is_err());
        let claude_error = resolve_permission_mode("claude", "yolo").unwrap_err().to_string();
        assert!(claude_error.contains("bypassPermissions (alias: full-access)"), "{claude_error}");
        assert!(resolve_permission_mode("claude", "read-only").is_err());
        assert!(resolve_permission_mode("claude", "all-access").is_err());
        // ACP / texo-agent catalogs are only known to the running runtime.
        assert!(known_permission_modes("antigravity").is_none());
        assert_eq!(resolve_permission_mode("antigravity", "build").unwrap(), "build");
        assert_eq!(resolve_permission_mode("grok", "full-access").unwrap(), "full-access");
        for bad in ["", "two words", "line\nbreak"] { assert!(resolve_permission_mode("opencode", bad).is_err()); }
        assert!(resolve_permission_mode("opencode", &"x".repeat(65)).is_err());
    }
}
