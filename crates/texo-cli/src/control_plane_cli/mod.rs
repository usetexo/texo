//! Thin CLI envelopes; all authority is in the broker.
use anyhow::{Result, bail};
use clap::{Args, Subcommand};
use serde_json::{Value, json};
use texo_proto::{
    broker::{Request, Response},
    control_plane::{ControlPlaneCommand as Command, ControlPlaneQuery as Query},
};
mod dispatch_cli;
mod ha_cli;
mod lock_cli;
mod task_cli;
pub use dispatch_cli::{Dispatch, dispatch};
pub use ha_cli::{Checkpoint, Ha};
pub use lock_cli::Lock;
pub use task_cli::Task;
#[derive(Args)]
pub struct Options {
    /// Reuse this ID to retrieve the original durable receipt.
    #[arg(long, global = true)]
    pub request_id: Option<String>,
}
#[derive(Subcommand)]
pub enum Approval {
    Ls {
        #[arg(long)]
        status: Option<String>,
        #[arg(long)]
        json: bool,
    },
    Resolve {
        id: String,
        #[arg(long)]
        option: String,
        #[arg(long)]
        note: Option<String>,
        #[arg(long)]
        head: Option<String>,
        #[arg(long)]
        json: bool,
    },
}
impl Approval {
    pub(super) fn intent(self) -> (&'static str, Value, bool) {
        match self {
            Self::Ls { status, json } => ("approval.list", json!({"status":status}), json),
            Self::Resolve {
                id,
                option,
                note,
                head,
                json,
            } => (
                "approval.resolve",
                json!({"id":id,"option_id":option,"note":note,"head":head}),
                json,
            ),
        }
    }
}
pub async fn task(at: Option<&str>, action: Task, options: Options) -> Result<()> {
    execute(at, action.arguments(), options).await
}
pub async fn ha(at: Option<&str>, action: Ha, options: Options) -> Result<()> {
    execute(at, action.intent(), options).await
}
pub async fn checkpoint(at: Option<&str>, action: Checkpoint, options: Options) -> Result<()> {
    execute(at, action.intent(), options).await
}
pub async fn lock(at: Option<&str>, action: Lock, options: Options) -> Result<()> {
    execute(at, action.intent(), options).await
}
pub async fn approval(at: Option<&str>, action: Approval, options: Options) -> Result<()> {
    execute(at, action.intent(), options).await
}
async fn execute(
    at: Option<&str>,
    (op, mut args, json): (&str, Value, bool),
    options: Options,
) -> Result<()> {
    let mut client = crate::broker(at).await?;
    if op == "checkpoint.publish" {
        let Response::CreationScope { scope } = client.request(Request::CreationScope).await?
        else {
            bail!("node identity unavailable")
        };
        args["checkpoint"]["source_node"] = json!(scope);
        args["checkpoint"]["handoff_ready"] = json!(true);
    }
    let request = if matches!(
        op,
        "task.list"
            | "task.get"
            | "task.summary"
            | "approval.list"
            | "resource_lock.list"
            | "ha.status"
            | "dispatch.status"
    ) {
        Request::ControlPlaneQuery {
            query: Query {
                v: 1,
                op: op.into(),
                args,
            },
        }
    } else {
        let id = options
            .request_id
            .unwrap_or_else(|| texo_proto::creation::Intent::new(None, None).request_id);
        eprintln!("request_id={id}");
        Request::ControlPlaneCommand {
            command: Command {
                v: 1,
                op: op.into(),
                args,
                request_id: id,
            },
        }
    };
    let Response::ControlPlaneReply { reply } = client.request(request).await? else {
        bail!("control-plane reply unavailable")
    };
    println!(
        "{}",
        if json {
            reply.to_string()
        } else {
            serde_json::to_string_pretty(&reply)?
        }
    );
    Ok(())
}
#[cfg(test)]
mod tests {
    use clap::Parser;
    #[test]
    fn commands_parse() {
        for args in [
            vec!["texo", "task", "add", "--title", "t", "--prompt", "p"],
            vec![
                "texo", "task", "add", "--title", "t", "--prompt", "p",
                "--folder", "f1", "--agent", "codex", "--model", "gpt-5",
                "--machine", "worker", "--isolation", "cow", "--cwd", "/tmp/work",
                "--policy", "default",
            ],
            vec!["texo", "task", "ls"],
            vec!["texo", "task", "show", "t"],
            vec!["texo", "task", "claim", "t", "--runner-node", "a", "--creation-request-id", "00000000-0000-4000-8000-000000000000", "--local-only"],
            vec!["texo", "task", "complete-review", "t", "--fence", "1", "--summary", "done", "--evidence", "session:abc"],
            vec!["texo", "task", "mark-attention", "t", "--reason", "failed", "--release-lease"],
            vec!["texo", "task", "approve", "t"],
            vec!["texo", "task", "reject", "t", "--note", "fix"],
            vec!["texo", "task", "cancel", "t"],
            vec!["texo", "dispatch", "status"],
            vec!["texo", "dispatch", "enable"],
            vec!["texo", "dispatch", "disable"],
            vec!["texo", "dispatch", "tick"],
            vec!["texo", "approval", "ls"],
            vec!["texo", "approval", "resolve", "a", "--option", "yes"],
            vec!["texo", "lock", "acquire", "--kind", "device", "--id", "a"],
            vec![
                "texo", "lock", "renew", "--kind", "device", "--id", "a", "--fence", "1",
            ],
            vec![
                "texo", "lock", "release", "--kind", "device", "--id", "a", "--fence", "1",
            ],
            vec!["texo", "lock", "ls"],
            vec!["texo", "ha", "status"],
            vec!["texo", "ha", "step-down"],
            vec![
                "texo",
                "checkpoint",
                "publish",
                "--task",
                "t",
                "--goal",
                "g",
            ],
            vec!["texo", "checkpoint", "resume", "t"],
        ] {
            assert!(crate::Cli::try_parse_from(&args).is_ok(), "{args:?}");
        }
    }
}
