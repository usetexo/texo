//! Thin CLI projection over the existing control-plane IPC envelopes.
use super::*;
#[derive(Subcommand, Debug)]
pub enum Ha {
    Status {
        #[arg(long)]
        scope: Option<String>,
        #[arg(long)]
        json: bool,
    },
    StepDown {
        #[arg(long)]
        scope: Option<String>,
        #[arg(long)]
        json: bool,
    },
}
#[derive(Subcommand, Debug)]
pub enum Checkpoint {
    Publish {
        #[arg(long)]
        task: String,
        #[arg(long)]
        goal: String,
        #[arg(long)]
        branch: Option<String>,
        #[arg(long = "commit")]
        commit_sha: Option<String>,
        #[arg(long = "next")]
        next_steps: Vec<String>,
        #[arg(long)]
        json: bool,
    },
    Resume {
        task_id: String,
        #[arg(long)]
        json: bool,
    },
}
impl Ha {
    pub(super) fn intent(self) -> (&'static str, Value, bool) {
        match self {
            Self::Status { scope, json } => ("ha.status", json!({"scope_id":scope}), json),
            Self::StepDown { scope, json } => ("ha.step_down", json!({"scope_id":scope}), json),
        }
    }
}
impl Checkpoint {
    pub(super) fn intent(self) -> (&'static str, Value, bool) {
        match self {
            Self::Publish {
                task,
                goal,
                branch,
                commit_sha,
                next_steps,
                json,
            } => (
                "checkpoint.publish",
                json!({"task_id":task,"release_lease":true,"checkpoint":{"goal":goal,"completed":[],"branch":branch,"commit_sha":commit_sha,"next_steps":next_steps}}),
                json,
            ),
            Self::Resume { task_id, json } => {
                ("checkpoint.resume_remote", json!({"task_id":task_id}), json)
            }
        }
    }
}
