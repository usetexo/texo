//! Conversation adapters shared by the CLI and the per-session host.
//! Hosted IO never touches process stdin/stdout. One kernel runtime lease and
//! the existing journal remain the execution authority in either entry point.
use std::pin::Pin;
use std::sync::Arc;
use anyhow::Result;
use clap::Parser;
use tokio::io::AsyncRead;
use crate::{Cli, Command, acp_app, agent_tools};

mod processes;
pub use processes::{enable_process_scope, exec_child, retire_session, terminate_processes};
pub(crate) use processes::{command, recover_processes, spawn};

pub type Output = Arc<dyn Fn(&str) -> Result<()> + Send + Sync>;

pub struct Io {
    pub(crate) input: Pin<Box<dyn AsyncRead + Send>>,
    pub(crate) sink: crate::agent_panel::Sink,
    pub(crate) journal_generation: Option<String>,
}

impl Io {
    pub fn hosted(input: impl AsyncRead + Send + 'static, output: Output, journal_generation: Option<String>) -> Self {
        Self { input: Box::pin(input), sink: crate::agent_panel::Sink::Host(output), journal_generation }
    }
    pub(crate) fn stdio() -> Self {
        Self {
            input: Box::pin(tokio::io::stdin()), sink: crate::agent_panel::Sink::Stdout,
            journal_generation: std::env::var(texo_proto::runtime::JOURNAL_GENERATION_ENV).ok(),
        }
    }
}

pub struct Panel(pub(crate) Command);

impl Panel {
    /// Parse the original argv, including fork and initial-prompt semantics.
    /// Management commands and another installation's binary stay external.
    pub fn parse(argv: &[String]) -> Option<Self> {
        if !texo_proto::agent_session::recoverable_command(argv)
            || argv.first().and_then(|p| std::path::Path::new(p).file_name())? != "texo" { return None; }
        let cli = Cli::try_parse_from(argv).ok()?;
        if cli.remote.is_some() { return None; }
        match cli.command {
            command @ (Command::CodexApp { .. } | Command::ClaudeApp { .. }
                | Command::ClaudeTmuxApp { stop: false, attach: None, .. }
                | Command::OpenCodeApp { .. } | Command::GrokApp { .. } | Command::MiniMaxApp { .. }
                | Command::KimiApp { .. } | Command::DeepSeekApp { .. }
                | Command::AntigravityApp { .. }) => Some(Self(command)),
            _ => None,
        }
    }

    pub async fn run(self, io: Io) -> Result<()> {
        let initial = |prompt: Vec<String>| (!prompt.is_empty()).then(|| prompt.join(" "));
        match self.0 {
            Command::CodexApp { fork_from, prompt } => crate::codex_app::run(initial(prompt), fork_from, io).await,
            Command::ClaudeApp { fork_from, prompt } => crate::claude_app::run(initial(prompt), fork_from, io).await,
            Command::ClaudeTmuxApp { fork_from, prompt, .. } => crate::claude_tmux_app::run(initial(prompt), fork_from, io).await,
            Command::DeepSeekApp { prompt } => crate::deepseek_app::run(initial(prompt), io).await,
            command => {
                let (vendor, tool, args, env, prompt, fork) = match command {
                    Command::OpenCodeApp { prompt, fork_from } => (&acp_app::OPENCODE, agent_tools::Tool::OpenCode,
                        vec!["acp"], vec![("TEXO_OPENCODE_PANEL".into(), "1".into())], prompt, fork_from),
                    Command::AntigravityApp { prompt, fork_from } => (&acp_app::ANTIGRAVITY, agent_tools::Tool::Antigravity,
                        vec!["acp"], vec![("TEXO_ANTIGRAVITY_PANEL".into(), "1".into())], prompt, fork_from),
                    Command::MiniMaxApp { prompt, fork_from } => (&acp_app::MINIMAX, agent_tools::Tool::MiniMax,
                        vec!["acp"], vec![], prompt, fork_from),
                    Command::KimiApp { prompt, fork_from } => (&acp_app::KIMI, agent_tools::Tool::Kimi,
                        vec!["acp"], vec![], prompt, fork_from),
                    Command::GrokApp { prompt, fork_from } => (&acp_app::GROK, agent_tools::Tool::Grok,
                        vec!["--no-auto-update", "agent", "--no-leader", "stdio"], vec![], prompt, fork_from),
                    _ => unreachable!("Panel only contains conversation adapters"),
                };
                let argv = std::iter::once(agent_tools::program(tool)).chain(args.into_iter().map(str::to_owned)).collect();
                acp_app::run(vendor, Ok(acp_app::Launch { argv, env }), initial(prompt), fork, io).await
            }
        }
    }

}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_interactive_adapters_can_be_embedded() {
        for name in ["codex-app", "claude-app", "claude-tmux-app", "opencode-app", "antigravity-app", "kimi-app", "grok-app", "deepseek-app", "minimax-app"] {
            assert!(Panel::parse(&["texo".into(), name.into()]).is_some(), "{name}");
        }
        for args in [vec!["texo", "new"], vec!["texo", "claude-tmux-app", "--stop"],
            vec!["texo", "claude-tmux-app", "--attach", "other"], vec!["texo-agent", "--stdio"],
            vec!["texo", "codex-app", "--unknown"], vec!["texo", "codex-app", "--remote", "elsewhere"]] {
            assert!(Panel::parse(&args.into_iter().map(str::to_owned).collect::<Vec<_>>()).is_none());
        }
        assert!(Panel::parse(&["texo".into(), "codex-app".into(), "--fork-from".into(), "original".into(), "hello".into()]).is_some());
    }
}
