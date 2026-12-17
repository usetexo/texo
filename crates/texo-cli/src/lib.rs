//!
//!
//!
//!
//!

pub mod panel_host;
pub use client::{is_unified_self, set_unified_self};
mod acp_app;
mod antigravity_turn;
mod agent_archive;
mod agent_elicitation;
mod agent_input_upload;
mod agent_panel;
mod agent_delivery;
mod agent_recovery;
mod agent_tasks;
mod agent_tools;
mod minimax_upgrade;
mod agent_router;
#[cfg(texo_internal)]
mod control_plane_cli;
mod attach;
mod background;
mod browser;
mod claude_app;
mod claude_catalog;
mod claude_costs;
mod claude_defaults;
mod claude_tmux_app;
pub use claude_tmux_app::{legacy_terminal_argv, stop_legacy_terminal};
mod cleanup;
mod client;
mod codex;
mod codex_app;
mod core_account;
mod core_service;
mod core_update;
mod update_base;
mod deepseek_app;
mod discover;
mod files;
mod tui_hooks;
pub use tui_hooks::prepare as prepare_tui_hooks;
mod hooks;
mod layout_ops;
mod kimi_turn;
mod mac_update;
mod management;
mod machine_names;
mod mode_memory;
mod model_memory;
mod multipath;
mod network;
mod network_platform;
mod network_service;
mod network_stream;
mod p2p;
mod relay;
mod relay_client;
mod relay_crypto;
mod remote;
mod schedule;
mod session_tasks;
mod session_result;
mod teams;
mod archive_api;
mod serve;
mod serve_stdio;
mod layout_host;
mod layout_sync;
mod serve_view;
mod workspaces_store;
mod settings_ops;
mod settings_transactions;
mod signal;
mod skill_install;
mod skill_runtime;
mod tui_view;
mod view;

use anyhow::{Context, Result, bail};
use clap::{CommandFactory, FromArgMatches, Parser, Subcommand};
use texo_proto::SessionKind;
use texo_proto::broker::{Request, Response};

use crate::client::Client;

#[derive(Parser)]
#[command(name = "texo", version, about = "Texo — multi-agent sessions and persistent workspaces")]
struct Cli {
    /// Run on a remote machine (stable short name from `texo remote ls`, or its JSON name field).
    ///
    /// Defaults to the local machine. When set, requests go to that machine's broker and sessions run there.
    #[arg(long, global = true)]
    remote: Option<String>,

    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    #[cfg(texo_internal)]
    Task { #[command(subcommand)] action:control_plane_cli::Task, #[command(flatten)] options:control_plane_cli::Options },
    /// Manage local control-plane auto-dispatch
    #[cfg(texo_internal)]
    Dispatch { #[command(subcommand)] action:control_plane_cli::Dispatch, #[command(flatten)] options:control_plane_cli::Options },
    #[cfg(texo_internal)]
    Approval { #[command(subcommand)] action:control_plane_cli::Approval, #[command(flatten)] options:control_plane_cli::Options },
    #[cfg(texo_internal)]
    Lock { #[command(subcommand)] action:control_plane_cli::Lock, #[command(flatten)] options:control_plane_cli::Options },
    #[cfg(texo_internal)]
    Ha { #[command(subcommand)] action:control_plane_cli::Ha, #[command(flatten)] options:control_plane_cli::Options },
    #[cfg(texo_internal)]
    Checkpoint { #[command(subcommand)] action:control_plane_cli::Checkpoint, #[command(flatten)] options:control_plane_cli::Options },
    /// Agent Teams: shared tasks, direct messages and coordinated shutdown
    Team(teams::TeamArgs),
    /// Sign in on macOS / Linux and add this standalone Core to the server list
    Login {
        #[arg(long)]
        email: Option<String>,
        #[arg(long)]
        name: Option<String>,
        #[arg(long, default_value = option_env!("TEXO_DEFAULT_SYNC_SERVER").unwrap_or(""))]
        server: String,
        /// Read the password from stdin (default: hidden terminal input)
        #[arg(long)]
        password_stdin: bool,
        /// Skip installing the user background service; the current broker keeps remote connections active
        #[arg(long)]
        no_service: bool,
    },
    /// Show the standalone Core account configuration and local broker status
    Status,
    /// Sign out and disable relay access while keeping existing sessions
    Logout,
    /// Run agents on a schedule.
    ///
    /// Schedules are stored in `$TEXO_HOME/schedules.sqlite3`. Install the OS user timer with `texo schedule agent install` to run even when the App is closed. Runs use headless `texo-agent --print`; output is saved in `$TEXO_HOME/schedule-logs/<id>/`.
    Schedule {
        #[command(subcommand)]
        action: schedule::Action,
    },
    /// Manage the standalone Core user background service
    Service {
        #[command(subcommand)]
        action: core_service::Action,
    },
    /// Manage the account virtual network
    Network {
        #[command(subcommand)]
        action: network::Action,
    },
    /// List all sessions
    Ls {
        /// Output session and machine identities; local queries also include workspace, folder and marker data from the account replica
        #[arg(long)]
        json: bool,
    },
    /// Query workspaces; UI selection and caller session ownership use separate commands
    Workspace { #[command(subcommand)] action: management::WorkspaceAction },
    /// Inspect browser profiles and read or interact with existing local pages (requires a compatible App; JSON output)
    Browser {
        /// Use a fixed browser request ID; query the original ID if the outcome is unknown instead of replaying the action
        #[arg(long, global=true, value_parser=browser::parse_request_id)] request_id: Option<String>,
        #[command(subcommand)] action: browser::Action,
    },
    /// Query a workspace's folder tree (stable IDs, parent folders and paths)
    Folder { #[command(subcommand)] action: management::FolderAction },
    /// Delegate parallel subtasks, read results and manage session ownership and manual markers
    Session { #[command(subcommand)] action: management::SessionAction },
    /// Compare the running Core version with this texo binary.
    ///
    /// Release verification uses this check because CFBundleVersion only identifies the App shell, not the running broker. Exits nonzero on a version mismatch.
    Doctor {
        #[arg(long)]
        json: bool,
    },
    /// Print local Claude effort cost multipliers relative to `high`.
    ///
    /// These values belong to the installed Claude binary, independently of session host age. Outputs a models JSON object, or an empty map if unavailable.
    EffortCosts,
    /// Check installed versions and updates for panel CLIs (Claude Code / Codex / OpenCode / DeepSeek).
    ///
    /// With no action, resolves each executable in a login shell and checks its installation source (Homebrew or npm). Install and upgrade actions stream the installer's output.
    #[command(name = "agent-tools")]
    AgentTools {
        #[command(subcommand)]
        action: Option<AgentToolsAction>,
        /// Output JSON for the App
        #[arg(long)]
        json: bool,
        /// Show installed versions without checking for updates
        #[arg(long)]
        offline: bool,
        /// Resolve agent executable paths only, to verify availability before local session creation
        #[arg(long, requires_all = ["json", "offline"])]
        paths_only: bool,
    },
    /// Query the original creation request; do not start again if the outcome is unknown
    Creation { request_id:String },
    /// Create a session
    New {
        #[command(flatten)]
        creation:CreationOptions,
        /// Working directory on the execution machine.
        ///
        /// Defaults to the current directory locally, or the remote machine's home directory with --remote.
        #[arg(long)]
        cwd: Option<std::path::PathBuf>,
        /// Attach after creating the session
        #[arg(long)]
        attach: bool,
        /// Run the command in a login shell to initialize PATH.
        ///
        /// Needed for sessions launched from a GUI whose launchd PATH may omit agent executables. Usually unnecessary in an interactive terminal.
        #[arg(long)]
        login: bool,
        /// Use an NDJSON event stream without a PTY (`agent_stream` session).
        ///
        /// For commands such as `claude -p --input-format stream-json --output-format stream-json`. An explicit command is required.
        #[arg(long)]
        stream: bool,
        /// Legacy compatibility; terminal processes use the native Texo PTY owner.
        #[arg(long, hide = true, conflicts_with = "stream")]
        tmux: bool,
        /// Session title; generated from content when omitted
        #[arg(long)]
        title: Option<String>,
        /// Parent session ID or `machine/ID`, as in the desktop New Child Session action.
        ///
        /// Records the relationship only; use `texo session spawn` for automatic follow-up.
        #[arg(long)]
        parent: Option<String>,
        #[command(flatten)]
        isolation: cleanup::IsolationOptions,
        /// Command to run; defaults to $SHELL
        #[arg(last = true)]
        command: Vec<String>,
    },
    /// Open a web session in the App.
    ///
    /// When called by an agent, the page becomes a child of that agent session, identified by $TEXO_SESSION.
    Open {
        #[command(flatten)]
        creation:CreationOptions,
        /// URL; defaults to https without a scheme, or http for local addresses
        url: String,
        #[command(flatten)]
        profile: browser::ProfileOptions,
        /// Do not attach to the current parent session
        #[arg(long)]
        detached: bool,
    },
    /// Open a folder or file as a file session.
    ///
    /// Like terminal and web sessions, but does not require a persistent host process.
    Files {
        #[command(flatten)]
        creation:CreationOptions,
        /// Folder or file; defaults to the current directory
        path: Option<std::path::PathBuf>,
    },
    /// List subdirectories on the broker's machine.
    ///
    /// Use `texo --remote core dirs /root` to inspect a remote path before creating a session.
    Dirs {
        /// Directory; defaults to the execution machine's home directory
        path: Option<std::path::PathBuf>,
    },
    /// Attach to a session.
    ///
    /// Official TUI sessions attach to their terminal interface. Remote sessions use a hidden helper terminal on the remote machine. The session keeps running after detaching.
    Attach {
        /// Session ID or an unambiguous prefix
        id: String,
        /// Disable the Ctrl-\\ detach shortcut.
        ///
        /// Use when the App embeds texo attach in its own PTY and handles detaching itself, so Ctrl-\\ reaches the session program.
        #[arg(long)]
        no_detach_key: bool,
        /// Attach to the raw event stream even for panel sessions (diagnostics)
        #[arg(long)]
        raw: bool,
    },
    /// Delete the session, stop all associated processes and clean up internal data and managed or isolated paths
    Kill {
        /// Session ID or an unambiguous prefix
        id: String,
        /// Clean up managed or isolated paths despite uncommitted or unpushed Git changes
        #[arg(long)]
        force: bool,
        /// Delete the session and processes while keeping managed or isolated paths
        #[arg(long, conflicts_with = "force")]
        keep_paths: bool,
        /// Output the cleanup report as JSON
        #[arg(long)]
        json: bool,
    },
    /// Archive the session, stop associated processes, clean temporary paths and move clean managed or isolated paths to same-volume trash
    Archive {
        /// Session ID or an unambiguous prefix
        id: String,
        /// Move paths to trash despite uncommitted or unpushed Git changes
        #[arg(long)]
        force: bool,
        /// Archive and stop processes without moving managed or isolated paths
        #[arg(long, conflicts_with = "force")]
        keep_paths: bool,
        /// Also archive active descendant child sessions (deepest first)
        #[arg(long, alias = "children")]
        with_children: bool,
        /// Output the cleanup report as JSON
        #[arg(long)]
        json: bool,
    },
    /// Unarchive the session and restore managed or isolated paths from same-volume trash (does not start the agent)
    Unarchive {
        /// Session ID or an unambiguous prefix
        id: String,
        /// Output the restoration report as JSON
        #[arg(long)]
        json: bool,
    },
    /// Sync archive status to the agent's own session list (Codex / OpenCode). Internal broker command.
    #[command(hide = true)]
    AgentArchive {
        /// codex / opencode
        tool: String,
        /// Agent session ID (Codex thread ID or OpenCode ses_...)
        id: String,
        /// Agent working directory
        #[arg(long)]
        cwd: std::path::PathBuf,
        /// Undo archiving
        #[arg(long)]
        undo: bool,
    },
    /// Restart an exited session and resume its Claude / Codex conversation
    Restart {
        /// Session ID or an unambiguous prefix
        id: String,
    },
    /// Report the current session state from scripts using $TEXO_SESSION
    Signal {
        #[command(subcommand)]
        state: SignalCommand,
    },
    /// Install a command link for external terminals (texo-dev for the Dev edition)
    InstallCli {
        /// Destination directory on PATH, defaults to ~/.local/bin
        #[arg(long)]
        bin_dir: Option<std::path::PathBuf>,
    },
    /// Read the built-in Agent Skill without installing it
    Skill {
        #[command(subcommand)]
        action: skill_runtime::Action,
    },
    /// Install, inspect or uninstall this edition’s Agent Skill (texo or texo-dev)
    InstallSkill {
        /// Defaults to all: install in ~/.agents and detect ~/.claude, ~/.codex and ~/.gemini/antigravity
        #[arg(long, value_enum, default_value_t = skill_install::Target::All)]
        target: skill_install::Target,
        /// Install in this directory instead of using --target
        #[arg(long)]
        dir: Option<std::path::PathBuf>,
        /// Install a small entry that reads guides from this edition's CLI
        #[arg(long, conflicts_with_all = ["status", "uninstall"])]
        lite: bool,
        /// Check installation status without changing files
        #[arg(long, conflicts_with = "uninstall")]
        status: bool,
        /// Uninstall skill files managed by texo install-skill
        #[arg(long)]
        uninstall: bool,
        /// Output JSON
        #[arg(long)]
        json: bool,
    },
    /// Connect Codex to the native panel using `codex app-server`.
    ///
    /// Uses an agent_stream session and the texo-agent NDJSON protocol. Conversations remain in ~/.codex/sessions and can be resumed with `codex resume`. Run `codex login` first if needed.
    #[command(name = "codex-app")]
    CodexApp {
        /// Fork another panel session's history and create a new provider conversation.
        ///
        /// Use a Texo session ID on the same machine. Applied on first launch only; restarts use fork.json.
        #[arg(long = "fork-from")]
        fork_from: Option<String>,
        /// Initial prompt; when omitted, read prompt JSON events from stdin
        prompt: Vec<String>,
    },
    /// Connect Claude Code to the native panel using `claude -p`.
    ///
    /// Uses an agent_stream session and NDJSON. Conversations remain in ~/.claude/projects and can be resumed with `claude --resume <id>`. Run `claude auth login` first if needed.
    #[command(name = "claude-app")]
    ClaudeApp {
        /// Fork another panel session's history and create a new provider conversation.
        ///
        /// Use a Texo session ID on the same machine. Applied on first launch only; restarts use fork.json.
        #[arg(long = "fork-from")]
        fork_from: Option<String>,
        /// Initial prompt; when omitted, read prompt JSON events from stdin
        prompt: Vec<String>,
    },
    /// Connect interactive Claude Code in a native PTY to the native chat panel
    #[command(name = "claude-tmux-app")]
    ClaudeTmuxApp {
        #[arg(long, hide = true)]
        stop: bool,
        /// Attach to an existing panel's Claude TUI without creating a new Claude process
        #[arg(long, conflicts_with_all = ["stop", "fork_from", "prompt"])]
        attach: Option<String>,
        /// Fork another panel session's history and create a new Claude conversation.
        ///
        /// Use a Texo session ID on the same machine. Applied on first launch only; restarts use fork.json.
        #[arg(long = "fork-from")]
        fork_from: Option<String>,
        prompt: Vec<String>,
    },
    /// Support legacy running Claude tmux hooks; new processes use terminal and session records
    #[command(name = "claude-tmux-hook", hide = true)]
    ClaudeTmuxHook {
        #[arg(long)]
        dir: std::path::PathBuf,
    },
    /// Connect OpenCode to the native panel using opencode acp
    #[command(name = "opencode-app")]
    OpenCodeApp {
        /// Fork another panel session's history and create a new provider conversation.
        ///
        /// Use a Texo session ID on the same machine. Applied on first launch only; restarts use fork.json.
        #[arg(long = "fork-from")]
        fork_from: Option<String>,
        prompt: Vec<String>,
    },
    /// Interactive Kimi terminal; send the initial prompt only after Kimi reports readiness
    #[command(name = "kimi-tui")]
    KimiTui { prompt: Option<String> },
    /// DeepSeek Harness dsh-tui terminal plugin
    #[command(name = "deepseek-tui")]
    DeepSeekTui { prompt: Option<String> },
    /// Launch the official MiniMax Code terminal
    #[command(name = "minimax-tui")]
    MiniMaxTui {
        /// Open MiniMax Code's session picker
        #[arg(long, conflicts_with = "prompt")]
        pick_session: bool,
        prompt: Option<String>,
    },
    /// Interactive Grok Build terminal
    #[command(name = "grok-tui")]
    GrokTui { prompt: Vec<String> },
    /// Connect Grok Build to the native panel using grok agent stdio
    #[command(name = "grok-app")]
    GrokApp {
        #[arg(long = "fork-from")]
        fork_from: Option<String>,
        prompt: Vec<String>,
    },
    /// Connect MiniMax Code to the native panel using mcode acp
    #[command(name = "minimax-app")]
    MiniMaxApp {
        #[arg(long = "fork-from")]
        fork_from: Option<String>,
        prompt: Vec<String>,
    },
    /// Connect Kimi Code CLI to the native panel using kimi acp
    #[command(name = "kimi-app")]
    KimiApp {
        #[arg(long = "fork-from")]
        fork_from: Option<String>,
        prompt: Vec<String>,
    },
    /// Connect Antigravity CLI to the native panel using agy acp
    #[command(name = "antigravity-app")]
    AntigravityApp {
        #[arg(long = "fork-from")]
        fork_from: Option<String>,
        prompt: Vec<String>,
    },
    /// Report Antigravity TUI status from Antigravity hooks.json
    #[command(name = "antigravity-hook", hide = true)]
    AntigravityHook { event: String },
    /// Connect DeepSeek Harness to the native panel using `dsh --profile acp`.
    ///
    /// Shares the OpenCode ACP adapter. Resolves dsh via TEXO_DSH_BIN, PATH, then `npx -y @deepseek-ai/dsh`. Credentials stay in ~/.dsh. Forking is unsupported by dsh ACP.
    #[command(name = "deepseek-app")]
    DeepSeekApp {
        /// Initial prompt; when omitted, read prompt JSON events from stdin
        prompt: Vec<String>,
    },
    /// Map agent event JSON to session status.
    ///
    /// Receives injected session hook payloads on stdin; legacy notify payload arguments remain supported.
    Hook {
        /// Event JSON; defaults to stdin
        payload: Option<String>,
        /// Sending agent (claude / codex), fixed during hook installation.
        ///
        /// Not inferred from the payload because fields overlap. Without this option, no conversation resume handle is recorded.
        #[arg(long)]
        agent: Option<String>,
        #[arg(long, hide = true)]
        metadata_only: bool,
    },
    /// Expose a local HTTP endpoint for clients such as phones.
    ///
    /// Adapts the broker's Unix socket to HTTP without interpreting the protocol.
    Serve {
        /// Listen address; defaults to loopback. Use a reachable address (such as Tailscale) for phones.
        #[arg(long, default_value = "127.0.0.1:7100")]
        listen: String,
        /// Pairing token; defaults to ~/.texo/run/serve-token (generated if missing)
        #[arg(long, value_parser = serve::parse_token_arg)]
        token: Option<String>,
        /// Print the pairing URL containing the plaintext token on stdout at startup
        #[arg(long)]
        show_token: bool,
        /// Connect this machine to the relay for clients that cannot reach it directly.
        ///
        /// Uses $TEXO_HOME/relay.json with account-derived end-to-end encryption. The relay forwards ciphertext and cannot decrypt it; no SSH configuration is required.
        #[arg(long)]
        relay: bool,
        /// Run the account virtual network gateway alongside --relay, sharing logical sessions for seamless multipath switching
        #[arg(long, hide = true)]
        network: bool,
        /// Serve the same protocol over stdin/stdout without opening a port.
        ///
        /// Internal transport invoked over SSH, authorized by the target machine's authorized_keys.
        #[arg(long)]
        stdio: bool,
    },

    /// Internal encrypted stdio transport for the desktop broker.
    #[command(hide = true)]
    RelayConnect {
        name: String,
        #[arg(long)]
        info: bool,
        #[arg(long, hide = true, requires = "info")]
        probe: bool,
        /// Skip P2P probing and use the encrypted relay.
        #[arg(long)]
        relay_only: bool,
    },
    #[command(hide = true)]
    CoreUpdateLaunch {
        #[arg(long)]
        script: std::path::PathBuf,
        #[arg(last = true)]
        args: Vec<String>,
    },
    Remote {
        #[command(subcommand)]
        action: RemoteAction,
    },
    /// Check, download and install Mac desktop updates
    Update {
        #[arg(long, value_enum, default_value = "native")]
        product: mac_update::Product,
        #[command(subcommand)]
        action: UpdateAction,
    },
    /// Stop this machine's broker for remote upgrades. Internal command executed directly on the target when the tunnel may be unavailable.
    #[command(hide = true)]
    BrokerStop,
    /// Report paths and version from the remote machine. Internal transport command.
    #[command(hide = true)]
    RemoteInfo {
        /// Also start this machine's broker
        #[arg(long)]
        start: bool,
    },
    /// Internal one-shot multi-host / multi-provider selector for auto-dispatch.
    #[cfg(texo_internal)]
    #[command(hide = true, name = "internal-dispatch-select")]
    InternalDispatchSelect,
}

#[derive(Subcommand)]
enum RemoteAction {
    /// Update a same-account Mac App or standalone Core, including older Core versions, without SSH
    Update {
        name: String,
        /// Actual parent session of the update maintenance session; defaults to local TEXO_SESSION
        #[arg(long)]
        parent: Option<String>,
    },
    /// Register and connect a same-account remote (requires --relay or a relay: target)
    Add {
        /// Stable short name for --remote; lowercase letters, digits and hyphens only
        name: String,
        /// Relay device name (with relay: prefix or --relay)
        host: String,
        /// Connect using the signed-in sync account
        #[arg(long)]
        relay: bool,
        /// Remote TEXO_HOME; defaults to ~/.texo on that machine
        #[arg(long)]
        texo_home: Option<String>,
        /// Absolute remote texo path; defaults to <texo_home>/bin/texo
        #[arg(long)]
        texo_bin: Option<String>,
        /// Do not connect automatically when the local broker starts
        #[arg(long)]
        no_auto: bool,
    },
    /// List remote display names, stable short names and connection status
    Ls {
        #[arg(long)]
        json: bool,
    },
    /// Remove from the local list without changing the remote machine
    Rm { name: String },
    /// Connect or reconnect a remote
    On { name: String },
    /// Disconnect the tunnel while keeping the remote registered
    Off { name: String },
    /// Compatibility command forwarding account connections to `texo remote update`
    Install {
        name: String,
        /// Removed legacy option (account updates install official release packages only)
        #[arg(long)]
        source: Option<std::path::PathBuf>,
        /// Removed legacy option (account updates install official release packages only)
        #[arg(long)]
        build_sha: Option<String>,
        /// Removed legacy option
        #[arg(long)]
        no_proxy: bool,
    },
}

#[derive(Subcommand)]
enum UpdateAction {
    Check,
    Prepare { #[arg(long)] build: Option<String> },
    Verify { #[arg(long)] stage: std::path::PathBuf },
    Status { #[arg(long)] stage: Option<std::path::PathBuf>, #[arg(long)] request: Option<String> },
    Install {
        #[arg(long)]
        stage: std::path::PathBuf,
        #[arg(long)]
        wait_pid: Option<u32>,
        #[arg(long)]
        relaunch: bool,
        #[arg(long)] request: Option<String>,
        #[arg(long)] retry_of: Option<String>,
    },
    #[command(hide = true)]
    Apply {
        #[arg(long)]
        stage: std::path::PathBuf,
        #[arg(long)]
        target: std::path::PathBuf,
        #[arg(long)]
        wait_pid: Option<u32>,
        #[arg(long)]
        relaunch: bool,
        #[arg(long)]
        relaunch_if_running: bool,
        #[arg(long)]
        receipt: Option<std::path::PathBuf>,
    },
}

#[derive(Subcommand)]
enum AgentToolsAction {
    /// Install using the official installer (claude / codex / opencode)
    Install { tool: String },
    /// Upgrade to the latest version using Homebrew or the agent's own updater
    Upgrade { tool: String },
}

#[derive(Subcommand)]
enum SignalCommand {
    #[command(flatten)]
    State(SignalState),
    /// Report sidebar progress, equivalent to terminal OSC 9;4.
    ///
    /// For scripts without a terminal. The broker clears progress on turn or session exit; scripts should clear it before exiting.
    Progress {
        /// Percentage from 0 to 100, or busy / error / pause / clear
        value: String,
        /// Optional percentage to retain for error / pause (0 to 100)
        percent: Option<u8>,
    },
}

#[derive(Subcommand)]
enum SignalState {
    /// Report that the session is working
    Busy {
        /// Current activity shown in the sidebar
        #[arg(long)]
        what: Option<String>,
    },
    /// Report that the session is waiting for user input
    Waiting {
        /// Reason for waiting
        #[arg(long)]
        why: Option<String>,
    },
    /// Report that the session is idle
    Idle,
    /// Report that the session has exited
    Exited {
        #[arg(long, default_value_t = 0)]
        code: i32,
    },
}

impl From<SignalState> for texo_proto::SessionState {
    fn from(s: SignalState) -> Self {
        match s {
            SignalState::Busy { what } => Self::Busy { what },
            SignalState::Waiting { why } => Self::Waiting { why },
            SignalState::Idle => Self::Idle,
            SignalState::Exited { code } => Self::Exited { code },
        }
    }
}

pub fn main() -> Result<()> {
    let matches = Cli::command().bin_name("texo").get_matches();
    let cli = Cli::from_arg_matches(&matches)?;
    let script_result = matches!(cli.command, Command::Session { action: management::SessionAction::Result(_) | management::SessionAction::Call(_) });
    let result = run_cli(cli);
    if script_result && let Err(error) = &result {
        if let Some(exit) = error.downcast_ref::<session_result::ScriptExit>() {
            std::process::exit(i32::from(exit.0));
        }
        eprintln!("{error:#}");
        std::process::exit(2);
    }
    result
}

fn run_cli(cli: Cli) -> Result<()> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    let result = runtime.block_on(run(cli));
    // Panel stdin stays open after an agent failure. Tokio's blocking stdin read
    // cannot be cancelled, so waiting for every blocking task here would hide the
    // exit from texo-session until the user sends another message. Cleanup is
    // awaited in run(); match the standalone texo-agent's bounded shutdown.
    runtime.shutdown_timeout(std::time::Duration::from_millis(100));
    result
}

async fn run(cli: Cli) -> Result<()> {
    if let Command::Skill { action } = &cli.command {
        if cli.remote.is_some() {
            bail!("Read the skill on the target machine without --remote");
        }
        return action.show();
    }
    // The downloaded installer must first release the old GUI/broker itself.
    // Its staged Apply command does not open business storage; the installed
    // App/remote-info --start performs migration after that handoff.
    if !matches!(&cli.command, Command::InstallCli { .. } | Command::InstallSkill { .. } | Command::Update { action: UpdateAction::Apply { .. }, .. }
        | Command::CoreUpdateLaunch { .. }) {
        texo_storage::root_migration::prepare_environment()?;
    }
    let at = cli.remote.as_deref();
    if at.is_some()
        && matches!(
            &cli.command,
            Command::Login { .. }
                | Command::Logout
                | Command::Status
                | Command::Schedule { .. }
                | Command::Service { .. }
                | Command::InstallCli { .. }
                | Command::InstallSkill { .. }
        )
    {
        bail!("Account, service, skill installation and schedule commands must run locally on the target machine; --remote is unsupported");
    }
    match cli.command {
        Command::Login {
            email,
            name,
            server,
            password_stdin,
            no_service,
        } => core_account::login(email, name, server, password_stdin, no_service).await,
        Command::Status => core_account::status().await,
        Command::Logout => core_account::logout().await,
        Command::Service { action } => core_service::run(action).await,
        Command::Ls { json: false } => list(at).await,
        Command::Ls { json: true } => management::list(at, None, None, true).await,
        Command::Workspace { action } => management::workspace(at, action).await,
        Command::Browser { action, request_id } => browser::run(at, action, request_id).await,
        Command::Folder { action } => management::folder(at, action),
        Command::Session { action } => management::session(at, action).await,
        Command::Doctor { json } => doctor(at, json).await,
        Command::EffortCosts => {
            let bin = std::env::var("TEXO_CLAUDE_BIN").unwrap_or_else(|_| "claude".into());
            let scan = claude_costs::scan_all(&bin).await;
            let default = claude_costs::default_model(&scan, &claude_costs::settings_path());
            println!(
                "{}",
                serde_json::json!({ "models": scan.models, "default": default })
            );
            Ok(())
        }
        Command::AgentTools {
            action,
            json,
            offline,
            paths_only,
        } => {
            if let Some(name) = at {
                let mut args = vec!["agent-tools".to_string()];
                if json {
                    args.push("--json".into());
                }
                if offline {
                    args.push("--offline".into());
                }
                if paths_only { args.push("--paths-only".into()); }
                match action {
                    None => {}
                    Some(AgentToolsAction::Install { tool }) => {
                        args.extend(["install".into(), tool])
                    }
                    Some(AgentToolsAction::Upgrade { tool }) => {
                        args.extend(["upgrade".into(), tool])
                    }
                }
                remote::agent_tools(name, &args).await
            } else {
                match action {
                    None => agent_tools::check(json, offline, paths_only).await,
                    Some(AgentToolsAction::Install { tool }) => {
                        agent_tools::act(agent_tools::Action::Install, &tool).await
                    }
                    Some(AgentToolsAction::Upgrade { tool }) => {
                        agent_tools::act(agent_tools::Action::Upgrade, &tool).await
                    }
                }
            }
        }
        Command::Creation {request_id} => {
            let mut client=broker(at).await?;
            let response=client.request(Request::GetCreation{request_id,resource:None}).await?;
            println!("{}",serde_json::to_string_pretty(&response)?);Ok(())
        }
        Command::New {
            creation,
            cwd,
            attach: then_attach,
            login,
            stream,
            tmux,
            title,
            parent,
            isolation,
            command,
        } => {
            let shape = NewShape { then_attach, login, stream, tmux, title, parent };
            new(at, cwd, command, shape, isolation, creation).await
        }
        Command::Open { url, detached, creation, profile } => open(at, url, detached, creation, profile).await,
        Command::Files { path,creation } => files(at, path,creation).await,
        Command::Dirs { path } => dirs(at, path).await,
        Command::Attach { id, no_detach_key, raw } => {
            if !raw && tui_view::open(at, &id, !no_detach_key).await? {
                return Ok(());
            }
            attach::run(attach::Options {
                id_prefix: id,
                detach_key: !no_detach_key,
                remote: cli.remote.clone(),
            })
            .await
        }
        Command::Kill { id, force, keep_paths, json } => cleanup::kill(at, &id, force, keep_paths, json).await,
        Command::Archive {
            id,
            force,
            keep_paths,
            with_children,
            json,
        } => cleanup::archive(at, &id, force, keep_paths, with_children, json).await,
        Command::Unarchive { id, json } => cleanup::unarchive(at, &id, json).await,
        Command::AgentArchive {
            tool,
            id,
            cwd,
            undo,
        } => agent_archive::run(&tool, &id, &cwd, undo).await,
        Command::Restart { id } => restart(at, &id).await,
        Command::Signal { state: SignalCommand::State(state) } => signal::report(state.into()).await,
        Command::Signal { state: SignalCommand::Progress { value, percent } } => signal::progress(&value, percent).await,
        Command::RemoteInfo { start } => remote::info(start).await,
        #[cfg(texo_internal)]
        Command::InternalDispatchSelect => agent_router::dispatch_select_stdin().await,
        Command::Schedule { action } => schedule::run(action).await,
        Command::BrokerStop => remote::stop_broker().await,
        Command::Serve {
            listen,
            token,
            show_token,
            stdio,
            relay: via_relay,
            network: with_network,
        } => {
            if stdio {
                serve_stdio::run().await
            } else if via_relay && with_network {
                relay::run_unified(relay::load()?).await
            } else if via_relay {
                relay::run(relay::load()?).await
            } else {
                serve::run(&listen, token, show_token).await
            }
        }

        Command::Network { action } => network::action(action).await,
        Command::RelayConnect {
            name,
            info,
            relay_only,
            probe,
        } => relay_client::run(&name, info, relay_only, probe).await,
        Command::CoreUpdateLaunch { script, args } => core_update::launch(&script, &args),
        Command::Remote { action } => match action {
            RemoteAction::Update { name, parent } => remote::update(&name, parent).await,
            RemoteAction::Add {
                name,
                host,
                relay,
                texo_home,
                texo_bin,
                no_auto,
            } => {
                remote::add(texo_proto::RemoteSpec {
                    name,
                    host: if relay { format!("relay:{host}") } else { host },
                    texo_home,
                    texo_bin,
                    auto: !no_auto,
                })
                .await
            }
            RemoteAction::Ls { json } => remote::list(json).await,
            RemoteAction::Rm { name } => remote::remove(&name).await,
            RemoteAction::On { name } => remote::set_connected(&name, true).await,
            RemoteAction::Off { name } => remote::set_connected(&name, false).await,
            RemoteAction::Install {
                name,
                source,
                build_sha,
                no_proxy,
            } => {
                remote::install(remote::InstallOptions {
                    name,
                    source,
                    build_sha,
                    no_proxy,
                })
                .await
            }
        },
        Command::Update { product, action } => match action {
            UpdateAction::Check => if product == mac_update::Product::Native { mac_update::check().await } else { mac_update::check_for(product).await },
            UpdateAction::Prepare { build } => if product == mac_update::Product::Native && build.is_none() { mac_update::prepare().await } else { mac_update::prepare_for(product, build.as_deref()).await },
            UpdateAction::Verify { stage } => mac_update::verify_stage_for(product, &stage),
            UpdateAction::Status { stage, request } => mac_update::status_for(product, stage.as_deref(), request.as_deref()),
            UpdateAction::Install {
                stage,
                wait_pid,
                relaunch, request, retry_of,
            } => if product == mac_update::Product::Native { mac_update::install(&stage, wait_pid, relaunch) } else { mac_update::install_for(product, &stage, wait_pid, relaunch, request.as_deref(), retry_of.as_deref()) },
            UpdateAction::Apply {
                stage,
                target,
                wait_pid,
                relaunch,
                relaunch_if_running,
                receipt,
            } => {
                mac_update::apply_for(
                    product, &stage,
                    &target,
                    wait_pid,
                    relaunch,
                    relaunch_if_running,
                    receipt.as_deref(),
                )
                .await
            }
        },
        command @ (Command::CodexApp { .. } | Command::ClaudeApp { .. }
            | Command::ClaudeTmuxApp { stop: false, attach: None, .. }
            | Command::OpenCodeApp { .. } | Command::GrokApp { .. } | Command::MiniMaxApp { .. }
            | Command::KimiApp { .. } | Command::DeepSeekApp { .. }
            | Command::AntigravityApp { .. }) => panel_host::Panel(command).run(panel_host::Io::stdio()).await,
        #[cfg(texo_internal)]
        Command::Task{action,options}=>control_plane_cli::task(at,action,options).await,
        #[cfg(texo_internal)]
        Command::Dispatch{action,options}=>control_plane_cli::dispatch(at,action,options).await,
        #[cfg(texo_internal)]
        Command::Approval{action,options}=>control_plane_cli::approval(at,action,options).await,
        #[cfg(texo_internal)]
        Command::Lock{action,options}=>control_plane_cli::lock(at,action,options).await,
        #[cfg(texo_internal)]
        Command::Ha{action,options}=>control_plane_cli::ha(at,action,options).await,
        #[cfg(texo_internal)]
        Command::Checkpoint{action,options}=>control_plane_cli::checkpoint(at,action,options).await,
        Command::Team(args) => teams::run(at, args).await,
        Command::ClaudeTmuxApp { stop, attach, .. } => {
            if let Some(id) = attach { claude_tmux_app::attach(&id).await }
            else if stop { claude_tmux_app::stop().await }
            else { unreachable!("interactive panel dispatched above") }
        }
        Command::ClaudeTmuxHook { dir } => claude_tmux_app::hook(&dir).await,
        Command::KimiTui { prompt } => {
            use std::os::unix::process::CommandExt;
            let kimi = agent_tools::program(agent_tools::Tool::Kimi);
            let error = if let Some(prompt) = prompt {
                std::process::Command::new(std::env::current_exe()?)
                    .args(["__session-host", "--kimi-pty", &prompt, &kimi]).exec()
            } else { std::process::Command::new(kimi).exec() };
            Err(error.into())
        }
        Command::DeepSeekTui { prompt } => {
            use std::os::unix::process::CommandExt;
            let mut child = std::process::Command::new(agent_tools::program(agent_tools::Tool::DeepSeekTui));
            if let Some(prompt) = prompt { child.args(["--", &prompt]); }
            Err(child.exec()).context("Cannot start dsh-tui. Run texo agent-tools install deepseek-tui on the execution machine and ensure pnpm is available")
        }
        Command::MiniMaxTui { pick_session, prompt } => {
            use std::os::unix::process::CommandExt;
            let mut child = std::process::Command::new(agent_tools::program(agent_tools::Tool::MiniMax));
            if pick_session {
                child.arg("--session");
            } else if let Some(text) = prompt {
                child.arg("--").arg(text);
            }
            Err(child.exec()).context("Cannot start mcode. Run texo agent-tools install minimax on the execution machine")
        }
        Command::GrokTui { prompt } => {
            use std::os::unix::process::CommandExt;
            let error = std::process::Command::new(agent_tools::program(agent_tools::Tool::Grok))
                .arg("--").args(prompt).exec();
            Err(error.into())
        }
        Command::AntigravityHook { event } => signal::from_antigravity_hook(&event).await,
        Command::Hook { payload, agent, metadata_only } => {
            signal::from_hook(
                payload,
                agent.as_deref().and_then(texo_proto::AgentTool::parse),
                metadata_only,
            )
            .await
        }
        Command::InstallCli { bin_dir } => install_cli_link(bin_dir),
        Command::Skill { .. } => unreachable!(),
        Command::InstallSkill {
            lite,
            target,
            dir,
            status,
            uninstall,
            json,
        } => skill_install::run(target, dir, status, uninstall, json, lite),
    }
}

fn install_cli_link(bin_dir: Option<std::path::PathBuf>) -> Result<()> {
    use std::path::PathBuf;
    let target = std::env::current_exe()?.canonicalize()?;
    let dir = match bin_dir {
        Some(dir) => dir,
        None => PathBuf::from(std::env::var_os("HOME").context("HOME is unset; specify --bin-dir")?)
            .join(".local/bin"),
    };
    std::fs::create_dir_all(&dir)?;
    let dir = dir.canonicalize()?;
    let name = if texo_proto::paths::default_home_name() == ".texo-dev" {
        "texo-dev"
    } else {
        "texo"
    };
    let link = dir.join(name);
    match std::os::unix::fs::symlink(&target, &link) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists
            && link.canonicalize().ok().as_ref() == Some(&target) => {}
        Err(error) => return Err(error)
            .with_context(|| format!("Cannot install {} at {}", target.display(), link.display())),
    }
    println!("{}", link.display());
    if !std::env::split_paths(&std::env::var_os("PATH").unwrap_or_default()).any(|path| path == dir) {
        eprintln!("Add {} to your terminal PATH to run {name}.", dir.display());
    }
    Ok(())
}

///
async fn broker(at: Option<&str>) -> Result<Client> {
    match at {
        Some(name) => Client::connect_remote(name).await,
        None => Client::connect().await,
    }
}

async fn list(at: Option<&str>) -> Result<()> {
    //
    let machine = machine_names::MachineName::selected(at);
    if at.is_some() {
        println!("Remote {}", machine.caption());
    } else if machine.display_name != machine.machine {
        println!("Local {}", machine.caption());
    }
    if at.is_none() && std::env::var_os("TEXO_HOME").is_some() {
        println!("TEXO_HOME={}", texo_proto::paths::root().display());
    }
    let mut client = broker(at).await?;
    let Response::Sessions { sessions } = client
        .request(Request::ListSessions {
            include_archived: true,
        })
        .await?
    else {
        bail!("Unexpected broker response");
    };
    print!("{}", view::render(&sessions));
    Ok(())
}

fn doctor_remotes(
    remotes: impl Iterator<Item = (texo_proto::RemoteSpec, Option<String>)>,
    report: &mut serde_json::Value,
    json: bool,
) {
    let labels = texo_proto::remote::RemoteLabels::load();
    let mut rows = Vec::new();
    for (spec, reported_label) in remotes {
        let label = labels.for_spec(&spec).or(reported_label.as_deref()).unwrap_or(&spec.name);
        if json {
            rows.push(serde_json::json!({"name":spec.name,"display_name":label}));
        } else {
            println!("Remote    {}", texo_proto::remote::machine_caption(&spec.name, label));
        }
    }
    if json { report["remotes"] = serde_json::json!(rows); }
}

///
async fn doctor(at: Option<&str>, json: bool) -> Result<()> {
    use serde_json::json;
    let machine = machine_names::MachineName::selected(at);
    let mut report = json!({"version":1,"machine":machine.machine,"display_name":machine.display_name,
                            "texo_build":texo_proto::BUILD_SHA,"broker":null});
    if !json {
        if at.is_some() || machine.machine != machine.display_name {
            println!("{}      {}", if at.is_some() { "Remote" } else { "Local" }, machine.caption());
        }
        if at.is_none() && std::env::var_os("TEXO_HOME").is_some() {
            println!("TEXO_HOME  {}", texo_proto::paths::root().display());
        }
        println!("texo      {}", texo_proto::BUILD_SHA);
    }

    if at.is_none() {
        report["edition"] = json!(texo_agent_protocol::texo_skill::EDITION);
        report["data_root"] = json!(texo_proto::paths::root().display().to_string());
        report["agent_skills"] = skill_runtime::diagnostics(json);
        report["skill_local_only"] = json!(texo_agent_protocol::texo_skill::LOCAL_ONLY);
    }
    if at.is_none() && let Some(stale) = skill_install::update_available() {
        report["skill_update_available"] = json!(stale);
        if stale && !json {
            println!("Skill     Managed Texo skill differs from this CLI. Inspect with texo install-skill --status");
        }
    }

    let existing = match at {
        Some(name) => Client::connect_remote(name).await.ok(),
        None => Client::connect_existing().await,
    };
    let Some(mut client) = existing else {
        if at.is_none() {
            let path = texo_proto::paths::remotes_file();
            match std::fs::read(&path) {
                Ok(bytes) => match serde_json::from_slice::<texo_proto::RemoteFile>(&bytes) {
                    Ok(file) => {
                        let identity = texo_proto::remote::LocalIdentity {
                            relay_name: Some(machine.machine.clone()),
                            hostname: rustix::system::uname().nodename().to_str().ok().map(str::to_owned),
                        };
                        let remotes = file.remotes.into_iter().filter(|spec| !identity.is_self(spec));
                        doctor_remotes(remotes.map(|spec| (spec, None)), &mut report, json);
                    }
                    Err(e) => eprintln!("Cannot parse remote configuration {}: {e}", path.display()),
                },
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => eprintln!("Cannot read remote configuration {}: {e}", path.display()),
            }
        }
        if json { println!("{report}"); } else { println!("broker    Not running (no listener on socket)"); }
        return Ok(());
    };

    let Some(broker) = client.hello().await else {
        if json {
            report["broker"] = json!({"compatible":false,"build":null});
            println!("{report}");
        }
        bail!(
            "The broker cannot report its version and predates this texo ({}).\n\
             It still owns the socket, preventing the newly installed Core from taking effect.",
            texo_proto::BUILD_SHA
        );
    };
    if json {
        report["broker"] = json!({"build":broker.build,"pid":broker.pid,"exe":broker.exe,
            "compatible":texo_proto::version::compatible(&broker.build, texo_proto::BUILD_SHA)});
    } else {
        println!("broker    {}  pid {}", broker.build, broker.pid);
    }
    if !json && let Some(exe) = &broker.exe {
        println!("          {exe}");
    }

    if let Response::Sessions { sessions } = client
        .request(Request::ListSessions {
            include_archived: true,
        })
        .await?
    {
        let stale: Vec<_> = sessions
            .iter()
            .filter(|s| matches!(&s.liveness, texo_proto::Liveness::Hosted { .. }))
            .filter(|s| match &s.host_build {
                Some(build) => !texo_proto::version::compatible(build, &broker.build),
                None => true,
            })
            .collect();
        if json {
            report["session_count"] = json!(sessions.len());
            report["stale_sessions"] = json!(stale.iter().map(|s| json!({"id":s.id,
                "title":s.display_name(),"host_build":s.host_build})).collect::<Vec<_>>());
        } else {
            println!(
                "Sessions  {} active, {} still running an older Core",
                sessions.len(),
                stale.len()
            );
            for s in &stale {
                println!(
                    "            {}  {}  {}",
                    s.id,
                    s.host_build.as_deref().unwrap_or("unknown version"),
                    s.display_name()
                );
            }
            if !stale.is_empty() {
                println!("          Close and reopen a tab to use the new version; releases preserve active sessions");
            }
        }
    }

    if at.is_none()
        && let Ok(Response::Remotes { remotes }) = client.request(Request::ListRemotes).await
    {
        let remotes = remotes.into_iter().filter(|remote| !remote.is_self)
            .map(|remote| (remote.spec, remote.display_name));
        doctor_remotes(remotes, &mut report, json);
    }
    if json { println!("{report}"); }
    if !texo_proto::version::compatible(&broker.build, texo_proto::BUILD_SHA) {
        bail!(
            "The broker is running {}, but this texo is {}; the running Core is out of date.",
            broker.build,
            texo_proto::BUILD_SHA
        );
    }
    Ok(())
}

#[derive(clap::Args,Default)]
struct CreationOptions {
    /// Target account workspace ID, independent of the working directory
    #[arg(long)]
    workspace:Option<String>,
    /// Target folder ID
    #[arg(long,requires="workspace")]
    folder:Option<String>,
    /// Reuse the original ID when retrying creation; content must match exactly
    #[arg(long)]
    request_id:Option<String>,
}
impl CreationOptions {
    async fn prepare(self,client:&mut Client,request:Request)->Result<Request> {
        self.prepare_for_resource(client, request, None, None).await
    }
    async fn prepare_for_resource(
        self, client: &mut Client, request: Request, resource: Option<&str>,
        spawn_fingerprint: Option<String>,
    ) -> Result<Request> {
        let Request::CreateSession{kind,title,parent}=request else {bail!("not a creation request")};
        let (workspace, folder) = if let Some(workspace) = self.workspace {
            (Some(workspace), self.folder)
        } else if let Some(id) = std::env::var("TEXO_SESSION").ok().filter(|s| !s.is_empty()) {
            let (workspace, folder) = management::creation_placement(&id)?;
            (Some(workspace), folder)
        } else {
            (std::env::var("TEXO_WORKSPACE").ok().filter(|s| !s.is_empty()), None)
        };
        let mut intent=texo_proto::creation::Intent::new(workspace,folder);
        intent.resource=resource.map(str::to_owned);
        if let Some(id)=self.request_id{intent.request_id=id;}
        client.creation_request_with_spawn(kind, title, parent, intent, spawn_fingerprint).await
    }
}

struct NewShape {
    then_attach: bool,
    login: bool,
    stream: bool,
    tmux: bool,
    title: Option<String>,
    parent: Option<String>,
}

async fn new(
    at: Option<&str>,
    cwd: Option<std::path::PathBuf>,
    command: Vec<String>,
    shape: NewShape,
    isolation: cleanup::IsolationOptions,
    creation:CreationOptions,
) -> Result<()> {
    let NewShape { then_attach, login, stream, tmux, title, parent } = shape;
    if let Some(title) = &title {
        anyhow::ensure!(!title.trim().is_empty(), "Title must not be empty");
    }
    if stream && command.is_empty() {
        anyhow::bail!(
            "--stream requires a command, for example: texo new --stream -- claude -p --input-format stream-json --output-format stream-json --verbose"
        );
    }
    //
    let cwd = match (cwd, at) {
        (Some(dir), _) => dir,
        (None, Some(name)) => remote_home(name).await.unwrap_or_default(),
        (None, None) => std::env::current_dir().context("Failed to get the current directory")?,
    };
    let mut client = broker(at).await?;
    let parent = match parent {
        Some(raw) if raw.contains('/') => {
            anyhow::ensure!(
                raw.split('/').count() == 2 && !raw.starts_with('/') && !raw.ends_with('/'),
                "Parent session must be an ID or machine/ID"
            );
            Some(texo_proto::SessionId::from_raw(raw))
        }
        Some(raw) => Some(resolve(&mut client, &raw).await?),
        None => None,
    };
    let prepared_isolation = cleanup::prepare_if_requested(&mut client, &cwd, &isolation, title.as_deref()).await?;
    let effective_cwd = prepared_isolation
        .as_ref()
        .map(|p| p.path.clone())
        .unwrap_or(cwd);

    let request=creation.prepare(&mut client,Request::CreateSession {
            kind: if stream {
                SessionKind::AgentStream {
                    command,
                    cwd: effective_cwd,
                    env: vec![],
                    login,
                }
            } else {
                SessionKind::Terminal {
                    command,
                    cwd: effective_cwd,
                    env: vec![],
                    login,
                    tmux,
                }
            },
            title: title.clone(),
            parent,
        }).await?;
    let Response::Session {session}=client.request(request)
        .await?
    else {
        bail!("Unexpected broker response");
    };
    cleanup::attach_after_create(&mut client, &session.id, prepared_isolation.as_ref(), &isolation).await?;
    if let Some(title) = title {
        client
            .request(Request::RenameSession { session: session.id.clone(), title: Some(title) })
            .await
            .context("Session created, but its title could not be set; retry with texo session rename")?;
    }

    if then_attach {
        attach::run(attach::Options {
            id_prefix: session.id.to_string(),
            detach_key: true,
            remote: at.map(str::to_string),
        })
        .await
    } else {
        println!("{}", session.id);
        Ok(())
    }
}

///
///
async fn open(at: Option<&str>, url: String, detached: bool, creation:CreationOptions, profile:browser::ProfileOptions) -> Result<()> {
    let profile = profile.resolve(at)?;
    let parent = if detached {
        None
    } else {
        std::env::var("TEXO_SESSION")
            .ok()
            .filter(|id| !id.is_empty())
            .map(texo_proto::SessionId::from_raw)
    };
    let mut client = broker(at).await?;

    let request=creation.prepare(&mut client,Request::CreateSession {
            kind: SessionKind::Web {
                url,
                // Live App resolves explicit identities; omission remains the built-in default.
                profile,
                on_host: false,
                binding_generation: 0, metadata_revision:0,
            },
            title: None,
            parent,
        }).await?;
    let Response::Session {session}=client.request(request)
        .await?
    else {
        bail!("Unexpected broker response");
    };
    println!("{}", session.id);
    Ok(())
}

///
async fn files(at: Option<&str>, path: Option<std::path::PathBuf>,creation:CreationOptions) -> Result<()> {
    let path = match path {
        Some(p) => p,
        None => std::env::current_dir().context("Failed to get the current directory")?,
    };
    let path =
        std::fs::canonicalize(&path).with_context(|| format!("Cannot open {}", path.display()))?;

    let mut client = broker(at).await?;
    let request=creation.prepare(&mut client,Request::CreateSession {
            kind: SessionKind::File { path },
            title: None,
            parent: None,
        }).await?;
    let Response::Session {session}=client.request(request)
        .await?
    else {
        bail!("Unexpected broker response");
    };
    println!("{}", session.id);
    Ok(())
}

///
async fn dirs(at: Option<&str>, path: Option<std::path::PathBuf>) -> Result<()> {
    let mut client = broker(at).await?;
    let Response::Dir { dir } = client
        .request(Request::ListDir {
            path: path.unwrap_or_default(),
        })
        .await?
    else {
        bail!("Unexpected broker response");
    };
    eprintln!("{}", dir.path.display());
    for entry in &dir.entries {
        println!("{}", entry.path.display());
    }
    if dir.truncated {
        eprintln!("(Showing the first {} entries; this directory contains more)", dir.entries.len());
    }
    Ok(())
}

///
async fn restart(at: Option<&str>, prefix: &str) -> Result<()> {
    let mut client = broker(at).await?;
    let id = resolve(&mut client, prefix).await?;
    let Response::Session { session } = client
        .request(Request::RestartSession {
            session: id,
            cols: None,
            rows: None,
        })
        .await?
    else {
        bail!("Unexpected broker response");
    };
    match &session.agent {
        Some(agent) => println!(
            "{} restarted, resuming {} conversation {} ({})",
            session.id,
            agent.tool.as_str(),
            agent.id,
            agent.cwd.display()
        ),
        None => println!("{} restarted", session.id),
    }
    Ok(())
}

///
async fn remote_home(name: &str) -> Option<std::path::PathBuf> {
    let mut local = Client::connect().await.ok()?;
    let Response::Remotes { remotes } = local.request(Request::ListRemotes).await.ok()? else {
        return None;
    };
    remotes
        .into_iter()
        .find(|r| r.spec.name == name)
        .and_then(|r| match r.state {
            texo_proto::RemoteState::Up { home, .. } => home.map(std::path::PathBuf::from),
            _ => None,
        })
}

async fn resolve(client: &mut Client, prefix: &str) -> Result<texo_proto::SessionId> {
    let Response::Sessions { sessions } = client
        .request(Request::ListSessions {
            include_archived: true,
        })
        .await?
    else {
        bail!("Unexpected broker response");
    };
    match texo_proto::broker::resolve_prefix(&sessions, prefix) {
        texo_proto::broker::Resolved::One(s) => Ok(s.id.clone()),
        texo_proto::broker::Resolved::None => bail!("No session ID starts with {prefix:?}"),
        texo_proto::broker::Resolved::Ambiguous(hits) => {
            let ids: Vec<String> = hits.iter().map(|s| s.id.to_string()).collect();
            bail!("{prefix:?} matches multiple sessions; use a longer prefix: {}", ids.join(" "))
        }
    }
}

#[cfg(test)] mod creation_cli_tests {
    use super::*;
    #[test]
    fn all_command_help_is_english() {
        fn check(command: &clap::Command, path: &str) {
            for help in [command.clone().render_help(), command.clone().render_long_help()] {
                let text = help.to_string();
                assert!(!text.chars().any(|c| ('\u{3400}'..='\u{9fff}').contains(&c)),
                    "Non-English help for {path}: {text}");
            }
            for child in command.get_subcommands() {
                check(child, &format!("{path} {}", child.get_name()));
            }
        }
        check(&Cli::command(), "texo");
    }
    #[test]fn creation_flags_are_explicit_and_folder_requires_workspace(){
        for command in ["new","open","files"] {
            let mut args=vec!["texo",command,"--workspace","proton","--folder","project","--request-id","c6de4f93-ec77-4816-97d3-1d2c35c2d84e"];
            if command=="open"{args.push("https://example.invalid");}
            assert!(Cli::try_parse_from(args).is_ok());
        }
        assert!(Cli::try_parse_from(["texo","new","--folder","project"]).is_err());
        for args in [&["texo","signal","busy"][..], &["texo","signal","progress","42"], &["texo","signal","progress","error","63"], &["texo","signal","progress","clear"]] {
            assert!(Cli::try_parse_from(args).is_ok(), "{args:?}");
        }
        assert!(Cli::try_parse_from(["texo","signal","progress","error","300"]).is_err(), "第二个数字是 u8");
        assert!(Cli::try_parse_from(["texo","creation","c6de4f93-ec77-4816-97d3-1d2c35c2d84e"]).is_ok());
    }

    #[test]
    fn serve_rejects_empty_or_whitespace_token_and_defaults_show_token_off() {
        for bad in ["", " ", "\t\n", "tok en", " leading", "trailing "] {
            let err = Cli::try_parse_from(["texo", "serve", "--token", bad])
                .err()
                .unwrap_or_else(|| panic!("serve must reject invalid token {bad:?}"));
            assert_eq!(err.kind(), clap::error::ErrorKind::ValueValidation);
        }
        let Command::Serve { token, show_token, .. } =
            Cli::try_parse_from(["texo", "serve"]).unwrap().command
        else {
            panic!("expected serve");
        };
        assert_eq!(token, None);
        assert!(!show_token);

        let Command::Serve { token, show_token, .. } =
            Cli::try_parse_from(["texo", "serve", "--token", "pair-secret-123"]).unwrap().command
        else {
            panic!("expected serve");
        };
        assert_eq!(token.as_deref(), Some("pair-secret-123"));
        assert!(!show_token);

        let Command::Serve { token, show_token, .. } =
            Cli::try_parse_from(["texo", "serve", "--token", "pair-secret-123", "--show-token"])
                .unwrap()
                .command
        else {
            panic!("expected serve");
        };
        assert_eq!(token.as_deref(), Some("pair-secret-123"));
        assert!(show_token);
    }
}

#[cfg(test)]
mod management_cli_tests {
    use super::*;

    #[test]
    fn login_uses_build_default_and_accepts_an_explicit_server() {
        for (args, expected) in [
            (vec!["texo", "login"], option_env!("TEXO_DEFAULT_SYNC_SERVER").unwrap_or("")),
            (vec!["texo", "login", "--server", "https://sync.example.org"], "https://sync.example.org"),
        ] {
            let Command::Login {server, ..} = Cli::try_parse_from(args).unwrap().command else {
                panic!("expected login")
            };
            assert_eq!(server, expected);
        }
    }
    #[test]
    fn management_help_and_legacy_syntax_remain_available() {
        use clap::CommandFactory;
        Cli::command().debug_assert();
        for args in [vec!["texo","ls"],vec!["texo","ls","--json"],vec!["texo","workspace","current","--json"],
            vec!["texo","workspace","of"],vec!["texo","folder","ls","--workspace","id","--json"],
            vec!["texo","session","show"],vec!["texo","session","move","abc","--workspace","id","--folder","f"],
            vec!["texo","session","set","abc","--tag","项目=coai-context","--tag","模块=texo CLI","--priority","high","--status","doing"],
            vec!["texo","session","rename","abc","--auto"],vec!["texo","session","rename","abc","新标题"]] {
            assert!(Cli::try_parse_from(&args).is_ok(),"{args:?}");
        }
    }
    #[test]
    fn contradictory_and_unknown_management_options_fail_before_sending() {
        for args in [vec!["texo","session","move","abc","--folder","f","--root"],
            vec!["texo","session","set","abc","--tag","t","--clear-tags"],
            vec!["texo","session","set","abc","--priority","critical"],
            vec!["texo","session","set","abc","--status","busy"],
            vec!["texo","session","ls","--folder","f"],
            vec!["texo","folder","ls"],vec!["texo","session","rename","abc"],
            vec!["texo","session","rename","abc","title","--auto"]] {
            assert!(Cli::try_parse_from(&args).is_err(),"{args:?}");
        }
    }
}

#[cfg(test)]
mod control_plane_gating_tests {
    use super::*;

    const CONTROL_PLANE_SUBCOMMANDS: [&str; 6] = [
        "task",
        "dispatch",
        "approval",
        "lock",
        "ha",
        "checkpoint",
    ];

    #[cfg(not(texo_internal))]
    #[test]
    fn external_edition_hides_and_rejects_control_plane_commands() {
        let cmd = Cli::command();
        let subcommands: Vec<&str> = cmd.get_subcommands().map(|c| c.get_name()).collect();
        for name in CONTROL_PLANE_SUBCOMMANDS
            .iter()
            .copied()
            .chain(["internal-dispatch-select"])
        {
            assert!(
                !subcommands.contains(&name),
                "external edition must not expose subcommand {name}"
            );
        }
        let help = cmd.clone().render_help().to_string();
        let long_help = cmd.clone().render_long_help().to_string();
        for rendered in [&help, &long_help] {
            for name in CONTROL_PLANE_SUBCOMMANDS {
                let prefix = format!("  {name}");
                assert!(
                    !rendered.lines().any(|line| {
                        line.strip_prefix(&prefix)
                            .is_some_and(|rest| rest.is_empty() || rest.starts_with(' '))
                    }),
                    "external help must not list {name}:\n{rendered}"
                );
            }
            assert!(
                !rendered.contains("internal-dispatch-select"),
                "external help must not mention internal-dispatch-select"
            );
        }
        for args in [
            &["texo", "dispatch", "status"][..],
            &["texo", "task", "ls"][..],
            &["texo", "approval", "ls"][..],
            &["texo", "lock", "ls"][..],
            &["texo", "ha", "status"][..],
            &["texo", "checkpoint", "get"][..],
            &["texo", "checkpoint", "resume", "t"][..],
            &["texo", "internal-dispatch-select"][..],
        ] {
            let err = Cli::try_parse_from(args)
                .err()
                .unwrap_or_else(|| panic!("external edition must reject {args:?}"));
            assert_eq!(
                err.kind(),
                clap::error::ErrorKind::InvalidSubcommand,
                "unexpected error kind for {args:?}: {err}"
            );
            assert_eq!(err.exit_code(), 2, "unexpected exit code for {args:?}");
        }
    }

    #[cfg(texo_internal)]
    #[test]
    fn internal_edition_exposes_and_parses_control_plane_commands() {
        let cmd = Cli::command();
        let subcommands: Vec<&str> = cmd.get_subcommands().map(|c| c.get_name()).collect();
        for name in CONTROL_PLANE_SUBCOMMANDS
            .iter()
            .copied()
            .chain(["internal-dispatch-select"])
        {
            assert!(
                subcommands.contains(&name),
                "internal edition must expose subcommand {name}"
            );
        }
        for args in [
            &["texo", "dispatch", "status"][..],
            &["texo", "task", "ls"][..],
            &["texo", "approval", "ls"][..],
            &["texo", "lock", "ls"][..],
            &["texo", "ha", "status"][..],
            &["texo", "checkpoint", "resume", "t"][..],
            &["texo", "internal-dispatch-select"][..],
        ] {
            assert!(
                Cli::try_parse_from(args).is_ok(),
                "internal edition must parse {args:?}"
            );
        }
    }
}
