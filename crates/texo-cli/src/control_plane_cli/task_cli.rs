//! Thin IPC command projection; state and coordination remain in the broker.
use super::*;

#[derive(Subcommand)]
pub enum Task {
    Add {
        #[arg(long)]
        title: String,
        #[arg(long)]
        prompt: String,
        #[arg(long)]
        workspace: Option<String>,
        #[arg(long)]
        folder: Option<String>,
        #[arg(long, default_value_t = 1, value_parser = clap::value_parser!(u8).range(0..=3))]
        priority: u8,
        #[arg(long)]
        role: Option<String>,
        #[arg(long)]
        agent: Option<String>,
        #[arg(long, requires = "agent")]
        model: Option<String>,
        #[arg(long)]
        machine: Option<String>,
        #[arg(long, value_parser = ["cow", "worktree", "none"])]
        isolation: Option<String>,
        #[arg(long, requires = "machine")]
        cwd: Option<String>,
        #[arg(long)]
        policy: Option<String>,
        #[arg(long = "tag")]
        tags: Vec<String>,
        #[arg(long)]
        json: bool,
    },
    Ls {
        #[arg(long)]
        status: Option<String>,
        #[arg(long)]
        workspace: Option<String>,
        #[arg(long)]
        json: bool,
    },
    Show {
        id: String,
        #[arg(long)]
        json: bool,
    },
    Claim {
        id: String,
        #[arg(long)]
        runner_node: String,
        #[arg(long)]
        session_id: Option<String>,
        #[arg(long)]
        creation_request_id: Option<String>,
        #[arg(long)]
        local_only: bool,
        #[arg(long)]
        json: bool,
    },
    CompleteReview {
        id: String,
        #[arg(long)]
        fence: i64,
        #[arg(long)]
        summary: String,
        #[arg(long = "evidence")]
        evidence_refs: Vec<String>,
        #[arg(long)]
        json: bool,
    },
    MarkAttention {
        id: String,
        #[arg(long)]
        reason: String,
        #[arg(long)]
        detail: Option<String>,
        #[arg(long)]
        fence: Option<i64>,
        #[arg(long)]
        release_lease: bool,
        #[arg(long)]
        json: bool,
    },
    Approve {
        id: String,
        #[arg(long)]
        note: Option<String>,
        #[arg(long)]
        json: bool,
    },
    Reject {
        id: String,
        #[arg(long)]
        note: String,
        #[arg(long)]
        json: bool,
    },
    Cancel {
        id: String,
        #[arg(long)]
        json: bool,
    },
}
impl Task {
    pub(crate) fn arguments(self) -> (&'static str, Value, bool) {
        match self {
            Self::Add {
                title,
                prompt,
                workspace,
                folder,
                priority,
                role,
                agent,
                model,
                machine,
                isolation,
                cwd,
                policy,
                tags,
                json,
            } => {
                let mut constraints = json!({});
                if let Some(role) = role {
                    constraints["role"] = json!(role);
                }
                if let Some(agent) = agent {
                    constraints["agent"] = json!(agent);
                }
                if let Some(model) = model {
                    constraints["model"] = json!(model);
                }
                if let Some(machine) = machine {
                    constraints["machine"] = json!(machine);
                }
                if let Some(isolation) = isolation {
                    constraints["isolation"] = json!(isolation);
                }
                if let Some(cwd) = cwd {
                    constraints["cwd"] = json!(cwd);
                }
                if let Some(policy) = policy {
                    constraints["router_policy"] = json!(policy);
                }
                if !tags.is_empty() {
                    constraints["tags"] = json!(tags);
                }
                let mut args = json!({"title":title,"prompt":prompt,"workspace":workspace,"priority":priority,"constraints":constraints});
                if let Some(folder) = folder {
                    args["folder"] = json!(folder);
                }
                ("task.create", args, json)
            }
            Self::Ls {
                status,
                workspace,
                json,
            } => (
                "task.list",
                json!({"status":status,"workspace":workspace}),
                json,
            ),
            Self::Show { id, json } => ("task.get", json!({"id":id}), json),
            Self::Claim {
                id,
                runner_node,
                session_id,
                creation_request_id,
                local_only,
                json,
            } => {
                let mut args = json!({"id":id,"runner_node":runner_node});
                if let Some(session_id) = session_id {
                    args["session_id"] = json!(session_id);
                }
                if let Some(creation_request_id) = creation_request_id {
                    args["creation_request_id"] = json!(creation_request_id);
                }
                if local_only {
                    args["local_only"] = json!(true);
                }
                ("task.claim", args, json)
            }
            Self::CompleteReview {
                id,
                fence,
                summary,
                evidence_refs,
                json,
            } => (
                "task.complete_review",
                json!({"id":id,"fencing_token":fence,"summary":summary,"evidence_refs":evidence_refs}),
                json,
            ),
            Self::MarkAttention {
                id,
                reason,
                detail,
                fence,
                release_lease,
                json,
            } => {
                let mut args = json!({"id":id,"attention_reason":reason});
                if let Some(detail) = detail {
                    args["dispatch_error"] = json!(detail);
                }
                if let Some(fence) = fence {
                    args["fencing_token"] = json!(fence);
                }
                if release_lease {
                    args["release_lease"] = json!(true);
                }
                ("task.mark_attention", args, json)
            }
            Self::Approve { id, note, json } => {
                ("task.approve", json!({"id":id,"note":note}), json)
            }
            Self::Reject { id, note, json } => ("task.reject", json!({"id":id,"note":note}), json),
            Self::Cancel { id, json } => ("task.cancel", json!({"id":id}), json),
        }
    }
}
