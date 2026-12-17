//! Narrow transport adapter over the native schedule service. No SQL or second ledger.
use super::*;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Draft {
    id: Option<String>,
    request_id: Option<String>,
    title: String,
    prompt: String,
    cwd: PathBuf,
    agent: String,
    permission: String,
    workspace: Option<String>,
    every: Option<String>,
    daily: Option<String>,
    once: Option<String>,
    #[serde(default)]
    disabled: bool,
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
enum Operation {
    Save { draft: Draft },
    Enable { id: String, enabled: bool },
    Remove { id: String },
    Run { id: String },
    Timer { enabled: bool },
}

#[derive(Debug)]
struct Rejected(String);
impl std::fmt::Display for Rejected {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for Rejected {}
fn validate<T>(result: Result<T>) -> Result<T> {
    result.map_err(|e| Rejected(format!("{e:#}")).into())
}

fn save(root: &Path, draft: Draft) -> Result<Task> {
    let Draft {
        id,
        request_id,
        title,
        prompt,
        cwd,
        agent,
        permission,
        workspace,
        every,
        daily,
        once,
        disabled,
    } = draft;
    // The renderer supplies one creation identity for the lifetime of its draft.
    // A lost reply can be reconciled by that exact id, without guessing by title.
    let creation = if id.is_none() {
        let intent = texo_proto::creation::Intent {
            request_id: request_id.unwrap_or_default(),
            resource: None,
            workspace: None,
            folder: None,
        };
        if !intent.valid() {
            return Err(Rejected("Missing a valid creation request ID".into()).into());
        }
        Some(intent.request_id)
    } else {
        None
    };
    if !cwd.is_absolute() {
        return Err(Rejected("Choose an absolute working directory on this machine".into()).into());
    }
    let input = TaskInput {
        title: Some(title),
        prompt: Some(prompt),
        template: None, loop_input: LoopInput::default(),
        cwd: Some(cwd),
        every,
        daily,
        once,
        permission,
        agent: Some(agent),
        agent_args: Vec::new(),
        no_workspace: workspace.is_none(),
        workspace,
    };
    edit_store(root, |store| {
        let existing_id = id.as_ref().or(creation.as_ref()).unwrap();
        let previous = store.tasks.iter().find(|t| &t.id == existing_id).cloned();
        if id.is_some() && previous.is_none() {
            return Err(Rejected(format!("Scheduled task {existing_id} not found")).into());
        }
        let mut next = validate(configured_task(root, input, previous.clone(), disabled))?;
        if let Some(creation) = creation {
            if let Some(previous) = previous {
                // Only an identical replay can return the original creation. It
                // must never overwrite an intervening CLI edit with a UI draft.
                if serde_json::to_value(&previous)? != serde_json::to_value(&next)? {
                    return Err(Rejected(
                        "This creation was already saved and its content has since changed; refresh and check the original task".into(),
                    )
                    .into());
                }
                return Ok(previous);
            }
            next.id = creation;
            store.tasks.push(next.clone());
        } else {
            *store.tasks.iter_mut().find(|t| t.id == next.id).unwrap() = next.clone();
        }
        Ok(next)
    })
}

fn reply(value: Result<Value>, mutation: bool) -> (u16, Vec<u8>) {
    match value {
        Ok(value) => (200, serde_json::to_vec(&value).unwrap()),
        Err(error) => {
            let rejected = error.downcast_ref::<Rejected>().is_some();
            let status = if rejected { 400 } else { 500 };
            (
                status,
                serde_json::to_vec(&json!({
                    "outcome": if mutation && !rejected { "unknown" } else { "rejected" },
                    "message": format!("{error:#}")
                }))
                .unwrap(),
            )
        }
    }
}

/// Shared by authenticated HTTP and stdio. Blocking ledger/service work stays off
/// the transport executor; timer CLI output never leaks into framed stdout.
pub async fn read(timer: bool) -> (u16, Vec<u8>) {
    let result = tokio::task::spawn_blocking(move || {
        if timer {
            Ok(serde_json::to_value(agent_snapshot(&root())?)?)
        } else {
            Ok(serde_json::to_value(list(&root())?)?)
        }
    })
    .await
    .unwrap_or_else(|e| Err(e.into()));
    reply(result, false)
}

async fn timer_change(enabled: bool) -> Result<Value> {
    let mut command = tokio::process::Command::new(std::env::current_exe()?);
    command
        .args([
            "schedule",
            "agent",
            if enabled { "install" } else { "uninstall" },
        ])
        .stdin(std::process::Stdio::null())
        .kill_on_drop(true);
    let output = tokio::time::timeout(Duration::from_secs(45), command.output())
        .await
        .context("System timer operation outcome is unconfirmed; refresh to verify")??;
    if !output.status.success() {
        bail!(
            "System timer operation did not complete: {}",
            String::from_utf8_lossy(&output.stderr[..output.stderr.len().min(16_384)])
        );
    }
    tokio::task::spawn_blocking(move || {
        let status = agent_snapshot(&root())?;
        if status.active != enabled {
            bail!("System timer status is unconfirmed; refresh to verify");
        }
        Ok(serde_json::to_value(status)?)
    })
    .await?
}

pub async fn write(body: &[u8]) -> (u16, Vec<u8>) {
    let operation = match serde_json::from_slice::<Operation>(body) {
        Ok(operation) => operation,
        Err(e) => return reply(Err(Rejected(format!("Invalid scheduled task request: {e}")).into()), true),
    };
    let result = match operation {
        Operation::Run { id } => run_once(&root(), &id)
            .await
            .and_then(|v| Ok(serde_json::to_value(v)?)),
        Operation::Timer { enabled } => timer_change(enabled).await,
        operation => tokio::task::spawn_blocking(move || {
            let root = root();
            match operation {
                Operation::Save { draft } => Ok(serde_json::to_value(save(&root, draft)?)?),
                Operation::Enable { id, enabled } => {
                    Ok(serde_json::to_value(set_enabled(&root, &id, enabled)?)?)
                }
                Operation::Remove { id } => {
                    remove(&root, &id)?;
                    Ok(json!({ "removed": id }))
                }
                _ => unreachable!(),
            }
        })
        .await
        .unwrap_or_else(|e| Err(e.into())),
    };
    reply(result, true)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn draft(root: &Path, request: &str) -> Draft {
        serde_json::from_value(
            json!({"request_id": request, "title":"项目检查", "prompt":"查看进展",
            "cwd":root, "agent":"texo-agent", "permission":"read-only", "workspace":null,
            "every":"30m", "disabled":true}),
        )
        .unwrap()
    }
    #[test]
    fn creation_replay_sqlite_and_cli_edits_share_one_authority() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let key = texo_proto::creation::Intent::new(None, None).request_id;
        let first = save(root, draft(root, &key)).unwrap();
        assert_eq!(first.id, key);
        assert!(!first.enabled);
        assert_eq!(save(root, draft(root, &key)).unwrap().id, key);
        assert_eq!(list(root).unwrap().len(), 1);
        assert!(root.join("schedules.sqlite3").is_file());
        let mut edit = draft(root, &key);
        edit.id = Some(first.id.clone());
        edit.title = "新名称".into();
        let edited = save(root, edit).unwrap();
        assert_eq!(edited.next_run_at_ms, first.next_run_at_ms);
        assert!(
            save(root, draft(root, &key)).is_err(),
            "replay must not clobber edits"
        );
        std::fs::write(store_path(root), r#"{"tasks":[]}"#).unwrap();
        assert_eq!(
            list(root).unwrap()[0].title,
            "新名称",
            "frozen JSON is never read again"
        );
        set_enabled(root, &key, true).unwrap();
        assert!(list(root).unwrap()[0].enabled);
        remove(root, &key).unwrap();
        assert!(list(root).unwrap().is_empty());
    }
    #[test]
    fn invalid_drafts_use_the_cli_validator_without_mutating_tasks() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let key = texo_proto::creation::Intent::new(None, None).request_id;
        for field in [
            "interval",
            "agent",
            "permission",
            "prompt",
            "cwd",
            "workspace",
            "once",
        ] {
            let mut d = draft(root, &key);
            match field {
                "interval" => d.every = Some("59s".into()),
                "agent" => d.agent = "missing-agent".into(),
                "permission" => d.permission = "unrestricted".into(),
                "prompt" => d.prompt = " ".into(),
                "cwd" => d.cwd = root.join("missing"),
                "workspace" => d.workspace = Some("missing".into()),
                _ => {
                    d.every = None;
                    d.once = Some("2020-01-01 09:00".into());
                }
            }
            let (status, _) = reply(save(root, d).map(|_| json!({})), true);
            assert_eq!(status, 400, "{field}");
            assert!(list(root).unwrap().is_empty());
        }
    }
    #[test]
    fn web_edits_preserve_cli_arguments_history_and_handle_all_time_rules() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let key = texo_proto::creation::Intent::new(None, None).request_id;
        let mut original = save(root, draft(root, &key)).unwrap();
        original.agent_args = vec!["--model".into(), "configured-model".into()];
        original.runs = 7;
        original.last = Some(Run {
            at_ms: now_ms(),
            session: Some("result".into()),
            status: "started".into(),
            late_ms: 0,
            error: None,
        });
        edit_store(root, |store| {
            store.tasks[0] = original.clone();
            Ok(())
        })
        .unwrap();
        let mut daily = draft(root, &key);
        daily.id = Some(key.clone());
        daily.every = None;
        daily.daily = Some("09:15".into());
        let edited = save(root, daily).unwrap();
        assert_eq!(
            edited.spec,
            Spec::Daily {
                hour: 9,
                minute: 15
            }
        );
        assert_eq!(edited.agent_args, original.agent_args);
        assert_eq!(edited.runs, 7);
        assert_eq!(edited.last.unwrap().session.as_deref(), Some("result"));
        assert_eq!(edited.created_at_ms, original.created_at_ms);
        assert!(!edited.enabled);
        let mut once = draft(root, &key);
        once.id = Some(key.clone());
        once.every = None;
        once.once = Some(fmt_local(now_ms() + 86_400_000));
        once.agent = "codex-app".into();
        let edited = save(root, once).unwrap();
        assert!(matches!(edited.spec, Spec::Once { .. }));
        assert!(
            edited.agent_args.is_empty(),
            "switching executor clears incompatible CLI arguments"
        );
    }
}
