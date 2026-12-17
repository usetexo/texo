#[cfg(unix)]
mod tui;
mod commands;
mod activity;
mod tool_environment;
mod request_store;
mod acp;
mod anthropic;
mod artifact_evidence;
mod attachments;
mod blockers;
mod browser;
mod browser_evidence;
mod computer;
mod checkpoint;
mod check_results;
mod check_attention;
mod check_context;
mod compaction;
mod completion;
mod context_cleanup;
mod preview;
mod config;
mod context_budget;
mod runtime_context;
mod source_policy;
mod execution_progress;
mod extensions;
mod generation;
mod go_catalog;
mod handoff;
mod host_power;
mod image_tool;
mod image_support;
mod instructions;
mod jobs;
mod json_io;
mod log_view;
mod lsp;
mod mcp;
mod mcp_http;
mod memory;
mod message_history;
mod model_instructions;
mod network;
mod oauth;
mod opencode;
mod output_recovery;
mod work_budget;
mod permissions;
mod plugins;
mod progress;
mod protocol;
mod configuration_receipts;
mod turn_cancel;
mod provider;
mod qianfan;
mod read_only_shell;
mod reasoning;
mod refactor;
mod research;
mod responses;
mod review_benchmark;
mod rpc;
mod runtime;
mod sandbox;
mod search;
mod settings;
mod skills;
mod store;
mod snapshot;
mod task_delivery;
mod task_control;
mod title;
mod tool_catalog;
mod tool_help;
mod tool_schema;
mod tool_repair;
mod tools;
mod trace;
mod edition;
mod transport;
mod turn_timing;
mod usage;
mod user_requests;
mod verification;
mod web_evidence;
mod web_fetch;
mod web_search;
mod workspace;

use anyhow::{Context, Result, bail};
use clap::{Parser, Subcommand};
use protocol::{Decision, Input, Mode};
use std::path::PathBuf;
use tokio::io::BufReader;

#[derive(Parser)]
#[command(version, about)]
struct Args {
    #[arg(long, hide = true)]
    scheduled_provider: bool,
    #[arg(long, hide = true)]
    scheduled_input: bool,
    #[arg(long, hide = true)]
    task_worker: Option<PathBuf>,
    #[command(subcommand)]
    command: Option<Management>,
    /// Start with this prompt (also used by ctx's task launchers).
    #[arg(long)]
    prompt: Option<String>,
    /// Speak texo-compatible NDJSON over stdin/stdout.
    #[arg(long)]
    stdio: bool,
    /// Speak the Agent Client Protocol v1 to an editor over stdio.
    #[arg(long, conflicts_with_all = ["stdio", "print", "prompt"])]
    acp: bool,
    /// Run one prompt and exit; actions needing interactive approval are denied.
    #[arg(long)]
    print: bool,
    /// Provider protocol; endpoint/model remain configurable.
    #[arg(long, env = "TEXO_AGENT_PROVIDER", value_enum)]
    provider: Option<config::ProviderKind>,
    /// Pin one saved Go subscription for this session, including ACP children.
    #[arg(long, env = "TEXO_AGENT_PROFILE_ID", conflicts_with_all = ["provider", "base_url"])]
    profile_id: Option<String>,
    /// Workspace directory; file tools cannot leave it.
    #[arg(long, default_value = ".")]
    cwd: PathBuf,
    /// Resume this session; otherwise TEXO_SESSION or a new identifier is used.
    #[arg(long, env = "TEXO_SESSION")]
    session: Option<String>,
    /// Fork from another session: copy its transcript into this one and continue separately.
    ///
    /// Takes the source Context session id on this machine. The copy happens once, the
    /// first time this session opens; later opens read `fork.json` and skip it.
    #[arg(long = "fork-from", conflicts_with = "acp")]
    fork_from: Option<String>,
    /// Session storage root (defaults to TEXO_HOME/agents inside ctx).
    #[arg(long, env = "TEXO_AGENT_HOME")]
    home: Option<PathBuf>,
    #[arg(long, env = "TEXO_AGENT_BASE_URL")]
    base_url: Option<String>,
    /// Private JSON configuration, read on the execution machine.
    #[arg(long, env = "TEXO_AGENT_CONFIG", global = true)]
    config: Option<PathBuf>,
    #[arg(long, env = "TEXO_AGENT_MODEL")]
    model: Option<String>,
    /// Model reasoning effort; default omits the vendor parameter.
    #[arg(long, env = "TEXO_AGENT_REASONING_EFFORT")]
    reasoning_effort: Option<String>,
    /// Permission mode (saved session selection, or auto for a new session).
    #[arg(long)]
    permission: Option<String>,
    /// Override this session's persisted memory policy before the first model request.
    #[arg(long, value_enum, conflicts_with = "acp")]
    memory_policy: Option<memory::Policy>,
    /// Maximum tool-enabled model rounds per turn; 0 means unlimited. May add one tool-free summary.
    #[arg(long, default_value_t = 0)]
    max_rounds: usize,
    /// Per-turn work seconds, checked between operations; 0 is unlimited. In-flight work may finish; adds one tool-free summary (at most 30s). Does not stop background tasks.
    #[arg(long, default_value_t = 0)]
    work_seconds: u64,
}

#[derive(Subcommand)]
enum Management {
    /// Read a session snapshot as ordinary JSON without starting a model or runtime.
    State { directory: PathBuf },
    /// Inspect or toggle project memory without starting a model, hooks or MCP.
    Memory {
        #[arg(default_value = "list", value_parser = ["list", "path", "read", "forget", "on", "off", "sources", "search"])]
        action: String,
        path: Option<String>,
    },
    /// Evaluate permission decisions only. Never execute proposed actions, hooks or MCP.
    BenchmarkReview {
        #[arg(long)]
        input: PathBuf,
        #[arg(long)]
        output: PathBuf,
        #[arg(long)]
        review_model: Option<String>,
    },
    /// Read/save private model settings or discover models (JSON over stdin/stdout).
    Settings {
        #[command(subcommand)]
        command: settings::Command,
    },
    /// Manage credentials for configured HTTP MCP servers.
    Mcp {
        #[command(subcommand)]
        command: McpCommand,
    },
    /// Search, install, package and remove explicitly selected plugins.
    Plugins {
        #[command(subcommand)]
        command: PluginCommand,
    },
    /// Locate diagnostics or export an offline HTML report. Set --session first.
    #[command(hide = !crate::edition::diagnostics_enabled())]
    Logs {
        #[command(subcommand)]
        command: LogCommand,
    },
    /// Manage persistent workers without starting a model turn. Set --session first.
    Tasks {
        #[command(subcommand)]
        command: TaskCommand,
    },
}
#[derive(Subcommand)]
enum LogCommand {
    /// Print the diagnostics path or export a private offline HTML report.
    Path,
    Export {
        #[arg(long)]
        output: PathBuf,
    },
}
#[derive(Subcommand)]
enum TaskCommand {
    List,
    Status {
        task_id: String,
    },
    Send {
        task_id: String,
        text: String,
    },
    Stop {
        task_id: String,
    },
    Approve {
        task_id: String,
        request_id: String,
        #[arg(value_parser=["allow_once","deny"])]
        decision: String,
    },
    Answer {
        task_id: String,
        request_id: String,
        text: String,
    },
}
#[derive(Subcommand)]
enum McpCommand {
    Login { server: String },
    Logout { server: String },
}
#[derive(Subcommand)]
enum PluginCommand {
    Search {
        #[arg(long)]
        registry: String,
        #[arg(default_value = "")]
        query: String,
    },
    #[command(alias = "update")]
    Install {
        #[arg(long)]
        registry: String,
        name: String,
    },
    List,
    /// Enable a reviewed exact plugin directory; takes effect in new sessions.
    Enable {
        path: PathBuf,
    },
    Disable {
        path: PathBuf,
    },
    Uninstall {
        name: String,
        sha256: String,
    },
    Pack {
        directory: PathBuf,
        #[arg(long)]
        output: PathBuf,
    },
}

fn main() -> Result<()> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    let result = runtime.block_on(run());
    // tokio's stdin uses a blocking read which aborting its async reader cannot stop.
    // Bound shutdown so a persistence failure reaches stderr and the session host even
    // while the host still holds stdin open. Normal child cleanup happens in run().
    runtime.shutdown_timeout(std::time::Duration::from_millis(100));
    result
}

async fn require_automated_subscription(kind: config::ProviderKind, base: Option<&str>) -> Result<()> {
    if kind == config::ProviderKind::KimiCode || texo_subscription::kimi_code_endpoint(base) {
        let root = edition::texo_root().context("未找到执行机器的 Texo 账号目录")?;
        texo_subscription::require(&root, "texo-agent", Some("kimi-code")).await?;
    }
    Ok(())
}

async fn run() -> Result<()> {
    let args = Args::parse();
    #[cfg(unix)]
    {
        use std::io::IsTerminal;
        if args.command.is_none() && args.task_worker.is_none() && !args.scheduled_provider
            && !args.scheduled_input && !args.print && !args.acp && !args.stdio
            && std::io::stdin().is_terminal() && std::io::stdout().is_terminal()
        {
            return tui::run(args.cwd).await;
        }
    }
    if let Some(Management::State { directory }) = &args.command {
        println!("{}", crate::snapshot::load(&directory.join("texo-agent-state.json"))?);
        return Ok(());
    }
    if let Some(path) = args.task_worker {
        return jobs::worker(path).await;
    }
    if args.print && args.prompt.is_none() {
        bail!("--print requires --prompt");
    }
    let mut configured = config::load(args.config.clone())?;
    if let Some(id) = &args.profile_id {
        configured.pin(id)?;
    }
    if args.scheduled_provider {
        let config = &configured;
        let base = args.base_url.as_deref().or(config.base_url.as_deref());
        let kind = if texo_subscription::kimi_code_endpoint(base) {config::ProviderKind::KimiCode}
            else {args.provider.unwrap_or(config.provider)};
        println!("{}", serde_json::to_string(&kind)?);
        return Ok(());
    }
    if let Some(Management::Memory { action, path }) = &args.command {
        let memory = memory::Memory::discover(&args.cwd, &configured)?;
        let command = format!("{action} {}", path.as_deref().unwrap_or_default());
        let value = memory::command(&memory, &command)?;
        if action == "path" {
            println!("{}", memory.directory.display());
        } else {
            println!("{}", serde_json::to_string_pretty(&value)?);
        }
        return Ok(());
    }
    if let Some(Management::BenchmarkReview {
        input,
        output,
        review_model,
    }) = &args.command
    {
        return review_benchmark::run(&configured, input, output, review_model.as_deref()).await;
    }
    if let Some(Management::Settings { command }) = &args.command {
        return settings::run(command, &configured).await;
    }
    if let Some(Management::Mcp { command }) = &args.command {
        let (server, login) = match command {
            McpCommand::Login { server } => (server, true),
            McpCommand::Logout { server } => (server, false),
        };
        let config = configured
            .mcp_servers
            .get(server)
            .context("Unknown configured MCP server")?;
        let url = config
            .url
            .as_deref()
            .context("OAuth requires an HTTP MCP server")?;
        return if login {
            oauth::login(
                url,
                config
                    .oauth
                    .as_ref()
                    .context("Configure oauth for this server first")?,
            )
            .await
        } else {
            oauth::logout(url)
        };
    }
    if let Some(Management::Plugins { command }) = &args.command {
        match command {
            PluginCommand::Search { registry, query } => {
                println!("{}", plugins::search(registry, query).await?)
            }
            PluginCommand::Install { registry, name } => {
                println!("{}", plugins::install(registry, name).await?)
            }
            PluginCommand::List => println!("{}", plugins::list()?),
            PluginCommand::Enable { path } => {
                plugins::configure(args.config.as_deref(), path, true)?
            }
            PluginCommand::Disable { path } => {
                plugins::configure(args.config.as_deref(), path, false)?
            }
            PluginCommand::Uninstall { name, sha256 } => plugins::uninstall(name, sha256)?,
            PluginCommand::Pack { directory, output } => plugins::pack(directory, output)?,
        }
        return Ok(());
    }
    plugins::apply(&mut configured)?;
    if let Some(kind) = args.provider {
        configured.provider = kind;
    }
    if args.scheduled_input {
        require_automated_subscription(configured.provider, args.base_url.as_deref().or(configured.base_url.as_deref())).await?;
    }
    let cwd = args
        .cwd
        .canonicalize()
        .context("Invalid working directory")?;
    if matches!(
        args.command,
        Some(Management::Tasks { .. } | Management::Logs { .. })
    ) && args.session.is_none()
    {
        bail!("Task/log management requires --session <session-id>");
    }
    let session = args.session.unwrap_or_else(|| protocol::id("session"));
    if !store::valid_id(&session) {
        bail!("Invalid session identifier");
    }
    let home = resolve_session_home(
        args.home,
        std::env::var_os("TEXO_HOME"),
        std::env::var_os("TEXO_SESSION"),
        std::env::var_os("HOME"),
        edition::default_home_name(),
    )
    .context("Set --home when HOME is unavailable")?;
    if let Some(Management::Logs { command }) = &args.command {
        edition::require_diagnostics()?;
        let directory = home.join(&session);
        match command {
            LogCommand::Path => println!("{}", directory.join("diagnostics").display()),
            LogCommand::Export { output } => {
                trace::export(&directory, output, &configured)?;
                println!("{}", output.join("index.html").display());
            }
        }
        return Ok(());
    }
    if let Some(Management::Tasks { command }) = &args.command {
        use serde_json::json;
        let (name, value) = match command {
            TaskCommand::List => ("task_list", json!({})),
            TaskCommand::Status { task_id } => ("task_status", json!({"task_id":task_id})),
            TaskCommand::Send { task_id, text } => {
                ("task_send", json!({"task_id":task_id,"text":text}))
            }
            TaskCommand::Stop { task_id } => ("task_stop", json!({"task_id":task_id})),
            TaskCommand::Approve {
                task_id,
                request_id,
                decision,
            } => (
                "task_reply",
                json!({"task_id":task_id,"request_id":request_id,"decision":decision}),
            ),
            TaskCommand::Answer {
                task_id,
                request_id,
                text,
            } => (
                "task_reply",
                json!({"task_id":task_id,"request_id":request_id,"answers":{"answer":text}}),
            ),
        };
        println!(
            "{}",
            jobs::execute(&home.join(session), name, &value).await?
        );
        return Ok(());
    }
    let mode: Option<Mode> = args
        .permission
        .map(|value| serde_json::from_value(value.into()))
        .transpose()
        .context("Permission must be read-only, plan, default, accept-edits or auto")?;
    let key = std::env::var("TEXO_AGENT_API_KEY")
        .ok()
        .or_else(|| {
            std::env::var(match configured.provider {
                config::ProviderKind::Openai | config::ProviderKind::OpenaiResponses => {
                    "OPENAI_API_KEY"
                }
                config::ProviderKind::QianfanTokenPlan => "QIANFAN_API_KEY",
                config::ProviderKind::KimiCode => "KIMI_API_KEY",
                config::ProviderKind::OpencodeGo | config::ProviderKind::OpencodeZen => "OPENCODE_API_KEY",
                config::ProviderKind::Anthropic => "ANTHROPIC_API_KEY",
            })
            .ok()
        })
        .or(configured.credentials().0);
    let key = if configured.pinned || !configured.legacy_credentials() { configured.credentials().0 } else { key };
    if (configured.pinned || !configured.legacy_credentials()) && (args.base_url.as_deref().is_some_and(|base|
        base.trim_end_matches('/') != configured.base_url.as_deref().unwrap_or(settings::default_url(configured.provider)).trim_end_matches('/'))
        || configured.provider != config::ProviderKind::OpencodeGo) {
        bail!("Go 套餐不能用于其他通道");
    }
    let key = if let Some(helper) = &configured.credentials().1 {
        Some(sandbox::credential(helper).await?)
    } else {
        key.or_else(|| (configured.provider == config::ProviderKind::OpencodeZen).then(|| "public".into()))
    };
    let base_url = args
        .base_url
        .or(configured.base_url.clone())
        .unwrap_or_else(|| {
            match configured.provider {
                config::ProviderKind::Openai | config::ProviderKind::OpenaiResponses => {
                    "https://api.openai.com/v1"
                }
                config::ProviderKind::QianfanTokenPlan => settings::default_url(config::ProviderKind::QianfanTokenPlan),
                config::ProviderKind::KimiCode => settings::default_url(config::ProviderKind::KimiCode),
                config::ProviderKind::OpencodeGo => "https://opencode.ai/zen/go/v1",
                config::ProviderKind::OpencodeZen => "https://opencode.ai/zen/v1",
                config::ProviderKind::Anthropic => "https://api.anthropic.com/v1",
            }
            .into()
        });
    let selection_override = configured.pinned || args.model.is_some() || args.reasoning_effort.is_some();
    let remembered = if selection_override {
        None
    } else {
        config::remembered_model_for(&configured, &base_url)
            .cloned()
            .filter(|entry| !entry.model.trim().is_empty())
    };
    let model = args
        .model
        .or_else(|| remembered.as_ref().map(|r| r.model.clone()))
        .or(configured.model.clone());
    let provider = match (key, model) {
        (Some(key), Some(model)) if !key.trim().is_empty() && !model.trim().is_empty() => {
            let mut catalog_provider = provider::Provider::new(key.clone(), base_url.clone(), model.clone())?;
            catalog_provider.kind = configured.provider;
            catalog_provider.model_protocols = configured.model_protocols.clone();
            go_catalog::hydrate(&mut catalog_provider);
            if catalog_provider.kind.is_opencode() && catalog_provider.effective_kind().is_err()
                && let Ok(catalog) = go_catalog::refresh(&catalog_provider, true, None).await {
                catalog.apply(&mut catalog_provider);
            }
            let build = |model: String| -> Result<provider::Provider> {
                let mut provider = provider::Provider::new(key.clone(), base_url.clone(), model)?;
                provider.kind = configured.provider;
                provider.key_command = configured.credentials().1;
                provider.bearer_auth = configured.bearer_auth;
                provider.configure_account(&configured);
                provider.selection_override = selection_override;
                provider.model_protocols = configured.model_protocols.clone();
                provider.protocol_catalog = catalog_provider.protocol_catalog.clone();
                provider.context_catalog = catalog_provider.context_catalog.clone();
                provider.catalog = catalog_provider.catalog.clone();
                if configured
                    .base_url
                    .as_deref()
                    .unwrap_or(settings::default_url(configured.provider))
                    .trim_end_matches('/')
                    == provider.base_url
                {
                    provider.effort_catalog = configured.model_efforts.clone();
                    provider.context_overrides = configured.model_contexts.clone();
                    provider.max_output_tokens = configured.max_output_tokens.map(std::num::NonZeroU32::get);
                }
                if let Some(effort) = args.reasoning_effort.as_deref() {
                    provider.set_effort(Some(effort))?;
                } else {
                    // The effort picked together with a remembered model stays its
                    // default; validate against the recorded capability first.
                    if let Some(entry) = remembered.as_ref().filter(|r| r.model == provider.model)
                        && !entry.effort_profile.levels.is_empty()
                    {
                        provider
                            .effort_catalog
                            .insert(entry.model.clone(), entry.effort_profile.clone());
                    }
                    let remembered_effort = remembered
                        .as_ref()
                        .filter(|r| r.model == provider.model)
                        .and_then(|r| r.reasoning_effort.clone());
                    if let Some(effort) = remembered_effort {
                        // The recorded pick may have lost effort support; start
                        // at the vendor default instead of refusing to start.
                        if provider.set_effort(Some(&effort)).is_err() {
                            provider.set_effort(None)?;
                        }
                    } else {
                        let effort = (configured.model.as_deref() == Some(&provider.model))
                            .then(|| configured.reasoning_effort.clone())
                            .flatten();
                        provider.set_effort(effort.as_deref())?;
                    }
                }
                provider.validate_output_limit()?;
                Ok(provider)
            };
            let mut provider = build(model.clone())?;
            // A remembered model can go stale (retired model or unmapped Go
            // protocol); the saved configuration default still starts the session.
            if let Some(entry) = remembered.as_ref()
                && provider.model == entry.model
                && configured
                    .model
                    .as_deref()
                    .is_some_and(|m| m != entry.model)
                && provider.effective_kind().is_err()
            {
                let fallback = configured.model.clone().context("配置缺少可用模型")?;
                provider = build(fallback)?;
            }
            settings::configure_reviewer(&mut provider, configured.permission_review.clone(), &configured).await?;
            Some(provider)
        }
        _ => None,
    };
    if args.print && provider.is_none() {
        bail!("Configure a model before --print");
    }
    if args.acp {
        return acp::run(home, configured, provider).await;
    }
    if let Some(source) = args.fork_from.as_deref() {
        store::adopt_fork(&home, &session, source, &cwd).context("分叉失败")?;
    }
    let recovering = args.stdio && std::env::var("TEXO_AGENT_RECOVERY").as_deref() == Ok("1");
    let mut store = store::Store::open_with_recovery(home.join(&session), &cwd, args.stdio, recovering)?;
    store.terminal_status = !args.stdio && !args.print && !args.acp && !jobs::is_worker();
    if let Some(policy) = args.memory_policy { store.state.memory_policy = policy; store.save()?; }
    let mode = mode
        .or(store.state.permission_mode)
        .or_else(|| {
            (store.is_new && !jobs::is_worker())
                .then(|| config::remembered_permission_mode(&configured))
                .flatten()
        })
        .unwrap_or_default();
    if !args.stdio && !args.print {
        eprintln!(
            "texo agent · session {session}\nCommands: /model ID, /effort default|LEVEL, /memory, /goal CONDITION|clear, /cancel, /allow, /allow-session, /deny, /quit\nSkills: /run, /verify, /run-skill-generator, /verification-methods, /debug, /code-review, /simplify, /doctor, /skill-creator, /batch\n> "
        );
    }
    let (sender, receiver) = tokio::sync::mpsc::channel(32);
    let _input_guard = args.print.then(|| sender.clone());
    if let Some(text) = args.prompt.filter(|_| !recovering) {
        sender
            .send(Ok(Input::Prompt {
                require_browser: false, request_id: None,
                sources: None,
                text,
                images: vec![],
                files: vec![],
            }))
            .await?;
    }
    let stdio = args.stdio;
    let one_shot = args.print;
    let reader = tokio::spawn(async move {
        if one_shot {
            return;
        }
        let mut lines = BufReader::new(tokio::io::stdin());
        loop {
            let read = mcp::line(&mut lines, 18 * 1024 * 1024);
            tokio::pin!(read);
            let result = loop {
                tokio::select! {
                    result = &mut read => break result,
                    _ = tokio::signal::ctrl_c() => { let _ = sender.send(Ok(Input::Cancel)).await; }
                }
            };
            let line = match result {
                Ok(Some(line)) => line.trim_end_matches(['\r', '\n']).to_owned(),
                Ok(None) => break,
                Err(error) => {
                    let _ = sender.send(Err(error)).await;
                    break;
                }
            };
            if !stdio && line.len() > 128 * 1024 {
                let _ = sender.send(Err(anyhow::anyhow!("Input too large"))).await;
                continue;
            }
            if !stdio && line == "/quit" {
                break;
            }
            let input = if stdio {
                serde_json::from_str::<Input>(&line).map_err(Into::into)
            } else {
                terminal_input(&line)
            };
            if sender.send(input).await.is_err() {
                break;
            }
        }
    });
    let result = runtime::run(
        store,
        provider,
        mode,
        session,
        receiver,
        args.stdio,
        args.max_rounds,
        args.work_seconds,
        configured,
        args.print,
    )
    .await;
    reader.abort();
    result
}
fn terminal_input(line: &str) -> Result<Input> {
    let mut parts = line.splitn(2, ' ');
    let command = parts.next().unwrap_or("");
    let argument = parts.next().unwrap_or("");
    Ok(match command {
        "/cancel" => Input::Cancel,
        "/compact" => Input::Compact,
        "/rewind" => Input::Rewind,
        "/checkpoints" => Input::Checkpoints,
        "/model" => Input::SelectModel {
            remember: true,
            model: Some(argument.into()),
            effort: None,
        },
        "/effort" => Input::SelectModel {
            remember: true,
            model: None,
            effort: Some(argument.into()),
        },
        "/answer" => Input::Answer {
            request_id: String::new(),
            answers: serde_json::json!({"answer":argument}),
            cancelled: false,
        },
        "/allow" | "/allow-session" | "/deny" => Input::Approval {
            approval_id: argument.into(),
            decision: match command {
                "/allow" => Decision::AllowOnce,
                "/allow-session" => Decision::AllowSession,
                _ => Decision::Deny,
            },
        },
        "/mode" => Input::SelectPermissionMode {
            remember: true,
            mode: serde_json::from_value(argument.into())?,
        },
        _ => Input::Prompt {
            require_browser: false, request_id: None,
            sources: None,
            text: line.into(),
            images: vec![],
            files: vec![],
        },
    })
}

fn resolve_session_home(
    arg_home: Option<PathBuf>,
    texo_home: Option<std::ffi::OsString>,
    texo_session: Option<std::ffi::OsString>,
    home: Option<std::ffi::OsString>,
    default_leaf: &str,
) -> Option<PathBuf> {
    if let Some(path) = arg_home {
        return Some(path);
    }
    if let Some(path) = texo_home.filter(|p| !p.is_empty()) {
        return Some(PathBuf::from(path).join("agents"));
    }
    let home = home.filter(|h| !h.is_empty()).map(PathBuf::from)?;
    if texo_session.is_some() {
        Some(
            home.join(edition::normalize_home_name(Some(default_leaf)))
                .join("agents"),
        )
    } else {
        Some(home.join(".texo-agent/sessions"))
    }
}

#[cfg(test)]
mod tests {
    use super::resolve_session_home;
    use std::ffi::OsString;
    use std::path::PathBuf;

    #[test]
    fn session_home_follows_explicit_arg_then_texo_home_then_edition_default() {
        assert_eq!(
            resolve_session_home(
                Some(PathBuf::from("/tmp/arg-home")),
                Some(OsString::from("/tmp/texo-home")),
                Some(OsString::from("abc")),
                Some(OsString::from("/Users/x")),
                ".texo-dev",
            ),
            Some(PathBuf::from("/tmp/arg-home"))
        );
        assert_eq!(
            resolve_session_home(
                None,
                Some(OsString::from("/tmp/texo-home")),
                None,
                Some(OsString::from("/Users/x")),
                ".texo-dev",
            ),
            Some(PathBuf::from("/tmp/texo-home/agents"))
        );
        assert_eq!(
            resolve_session_home(
                None,
                Some(OsString::from("")),
                Some(OsString::from("abc")),
                Some(OsString::from("/Users/x")),
                ".texo-dev",
            ),
            Some(PathBuf::from("/Users/x/.texo-dev/agents"))
        );
        assert_eq!(
            resolve_session_home(
                None,
                None,
                Some(OsString::from("abc")),
                Some(OsString::from("/Users/x")),
                ".texo-dev",
            ),
            Some(PathBuf::from("/Users/x/.texo-dev/agents"))
        );
        assert_eq!(
            resolve_session_home(
                None,
                None,
                None,
                Some(OsString::from("/Users/x")),
                ".texo-dev",
            ),
            Some(PathBuf::from("/Users/x/.texo-agent/sessions"))
        );
    }
}
