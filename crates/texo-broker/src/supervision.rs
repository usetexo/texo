//! Backward-compatible supervision API, now backed by Agent Teams. No separate
//! scheduler, wake budget or mutable parent/child business authority remains.
use super::Broker;
use crate::team_store as store;
use anyhow::{Context, Result, ensure};
use texo_proto::{
    Liveness, SessionId, SessionKind, SessionState,
    broker::{Envelope, Request, Response},
    supervision::{Action, Child},
    teams::*,
};
use serde_json::{Value, json};
use std::{path::Path, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::UnixStream,
};
pub(super) fn observation(result: Value) -> Value {
    let status = match result["status"].as_str() {
        Some(
            s @ ("not_received" | "accepted" | "running" | "waiting" | "background" | "completed"
            | "incomplete" | "failed" | "cancelled" | "interrupted" | "superseded"
            | "archived" | "route_changed" | "disconnected"),
        ) => s,
        _ => "unknown",
    };
    // Persist bounded control metadata, never child-authored output/prompts.
    json!({"status":status,"sequence":result["sequence"].as_u64().unwrap_or(0),
            "journal_sequence":result["journal_sequence"],"cancel_sequence":result["cancel_sequence"],"human_sequence":result["human_sequence"],"permission_sequence":result["permission_sequence"],"permission_mode_current":result["permission_mode_current"],"quota":result["quota"],"agent":result["agent"],"capabilities":result["capabilities"],"epoch":result["epoch"],"request_id":result["request_id"],"verified":false,
            "accepted":result["accepted"]==true,"finished":result["finished"]==true,
            "pending":result["pending"].as_array().map(|a|a.iter().take(32).map(|e|json!({"request_id":e["request_id"],"approval_id":e["approval_id"]})).collect::<Vec<_>>()).unwrap_or_default()})
}
async fn peer_request(
    seq: &mut u64,
    lines: &mut tokio::io::Lines<BufReader<tokio::net::unix::OwnedReadHalf>>,
    writer: &mut tokio::net::unix::OwnedWriteHalf,
    request: Request,
) -> Result<Response> {
    *seq += 1;
    let bytes = format!("{}\n", serde_json::to_string(&Envelope::new(*seq, request))?);
    writer.write_all(bytes.as_bytes()).await?;
    loop {
        let line = lines.next_line().await?.context("remote Core disconnected")?;
        let response: Envelope<Response> = serde_json::from_str(&line)?;
        if response.seq == Some(*seq) {
            if let Response::Error { message } = response.body { anyhow::bail!("{message}"); }
            return Ok(response.body);
        }
    }
}

pub(super) async fn rpc(
    root: &Path,
    remote: &str,
    requests: Vec<Request>,
    expected: Option<&Value>,
) -> Result<Vec<Response>> {
    texo_proto::validate_remote_name(remote).map_err(anyhow::Error::msg)?;
    tokio::time::timeout(Duration::from_secs(3), async {
        let socket = texo_proto::paths::remote_socket_in(&root.join("run"), remote);
        let stream = UnixStream::connect(socket).await?;
        let (rd, mut wr) = stream.into_split();
        let mut lines = BufReader::new(rd).lines();
        let mut out = Vec::new();
        let mut seq = 0;
        for (i, req) in requests.into_iter().enumerate() {
            if let Some(session) = texo_proto::broker::automated_target(&req) {
                let hello = peer_request(&mut seq, &mut lines, &mut wr, Request::Hello).await?;
                if !texo_proto::broker::has_subscription_guard(&hello) {
                    let observed = peer_request(&mut seq, &mut lines, &mut wr, Request::AgentSession {
                        session: session.clone(), control: texo_proto::agent_session::Action::Observe
                    }).await?;
                    ensure!(texo_proto::broker::legacy_unrestricted_session(&observed),
                        texo_proto::broker::LEGACY_SUBSCRIPTION_MESSAGE);
                }
            }
            let reply = peer_request(&mut seq, &mut lines, &mut wr, req).await?;
            let rebound = i == 0 && matches!(&reply, Response::CreationScope {scope}
                if expected.is_some_and(|wanted| serde_json::to_value(scope).ok().as_ref() != Some(wanted)));
            out.push(reply);
            if rebound { break; }
        }
        Ok::<_, anyhow::Error>(out)
    })
    .await
    .context("remote Core query timed out")?
}
impl Broker {
    fn supervision_root(&self) -> Result<&Path> {
        self.state_path.parent().context("Missing Core root")
    }
    pub(crate) async fn supervision_state(&self, session: &SessionId) -> Result<Value> {
        let path = self
            .supervision_root()?
            .join("agents")
            .join(session.as_str())
            .join("events.jsonl");
        let cache = self.supervision_history.clone();
        tokio::task::spawn_blocking(move || cache.task(&path, None)).await?
    }
    #[cfg(texo_internal)]
    pub(crate) async fn supervision_answer(&self, session: &SessionId) -> Result<Value> {
        let path = self
            .supervision_root()?
            .join("agents")
            .join(session.as_str())
            .join("events.jsonl");
        let cache = self.agent_history.clone();
        tokio::task::spawn_blocking(move || cache.task(&path, None)).await?
    }
    pub(super) async fn observe_session(&self, session: &SessionId) -> Result<Value> {
        let path = self
            .supervision_root()?
            .join("agents")
            .join(session.as_str())
            .join("events.jsonl");
        let result = if path.exists() {
            self.supervision_state(session).await?
        } else {
            json!({"status":"not_received","accepted":false,"finished":false})
        };
        Ok(observation(result))
    }
    pub(super) async fn follow_local_child(&self, session: &texo_proto::Session) -> Result<()> {
        let SessionKind::AgentStream { env, .. } = &session.kind else {
            return Ok(());
        };
        if env
            .iter()
            .any(|(k, v)| k == "TEXO_SESSION_FOLLOW" && v == "off")
        {
            return Ok(());
        }
        let Some(parent) = session.parent.as_ref() else {
            return Ok(());
        };
        if parent.as_str().contains('/') {
            return Ok(());
        }
        let target = self
            .lock()
            .sessions()
            .iter()
            .find(|s| &s.id == parent)
            .cloned();
        if self
            .local_team(parent)?
            .is_some_and(|team| team.lead != *parent)
        {
            return Ok(());
        }
        if target.is_some_and(|s| !s.archived && matches!(s.kind, SessionKind::AgentStream { .. }))
        {
            self.supervision_action(Action::Follow {
                parent: parent.clone(),
                child: Child {
                    session: session.id.clone(),
                    remote: None,
                },
            })
            .await?;
        }
        Ok(())
    }

    pub(super) async fn supervision_action(&self, action: Action) -> Result<Value> {
        let actor = match &action {
            Action::Follow { parent, .. }
            | Action::Status { parent }
            | Action::Pause { parent }
            | Action::Resume { parent, .. }
            | Action::Acknowledge { parent, .. } => parent.clone(),
        };
        let target = self
            .lock()
            .sessions()
            .iter()
            .find(|s| s.id == actor)
            .cloned()
            .context("Parent session not found")?;
        ensure!(
            matches!(target.kind, SessionKind::AgentStream { .. }),
            "Parent must be a native agent session"
        );
        match action {
            Action::Follow { child, .. } => {
                ensure!(
                    texo_proto::agent_session::valid_request_id(child.session.as_str()),
                    "Invalid child session ID"
                );
                ensure!(
                    child.session != actor,
                    "Cannot follow yourself, including through a remote alias"
                );
                self.team_follow(
                    actor.clone(),
                    Location {
                        session: child.session,
                        remote: child.remote,
                    },
                )
                .await?;
            }
            Action::Pause { .. } | Action::Resume { .. } => {
                let pause = matches!(action, Action::Pause { .. });
                ensure!(
                    pause || !target.archived,
                    "Restore the parent record before resuming"
                );
                self.team_action(Control {
                    actor: actor.clone(),
                    team: None,
                    request_id: format!(
                        "compat-{}{}",
                        SessionId::generate(),
                        SessionId::generate()
                    ),
                    command: if pause {
                        texo_proto::teams::Action::Pause
                    } else {
                        texo_proto::teams::Action::Resume
                    },
                })
                .await?;
            }
            Action::Acknowledge {
                child,
                sequence,
                status,
                ..
            } => {
                let team = self.local_team(&actor)?.context("Parent has no team")?;
                ensure!(
                    team.lead == actor,
                    "Only the lead acknowledges member results"
                );
                ensure!(
                    team.members
                        .iter()
                        .any(|m| m.location.session == child.session
                            && m.location.remote == child.remote),
                    "Unknown member location"
                );
                let messages = store::all::<Message>(
                    store::open(self.supervision_root()?)?.lock().connection(),
                    &format!("messages:{}", team.id),
                )?;
                for message in messages {
                    if message.sender_session == child.session
                        && message.recipient_session == actor
                        && message.delivery == "queued"
                        && matches!(
                            message.kind,
                            MessageKind::IdleNotification | MessageKind::FailureNotification
                        )
                    {
                        let body: Value = serde_json::from_str(&message.text)?;
                        if body["sequence"] == sequence && body["status"] == status {
                            store::mark_delivery(
                                self.supervision_root()?,
                                &team.id,
                                &team.epoch,
                                &message.id,
                                "acknowledged",
                            )?;
                        }
                    }
                }
            }
            Action::Status { .. } => {}
        }
        let Some(team) = self.local_team(&actor)? else {
            return Ok(
                json!({"session":actor,"team":null,"children":[],"paused":false,"reason":null}),
            );
        };
        ensure!(
            team.lead == actor,
            "This session is a teammate; use texo team status"
        );
        let lead = team
            .members
            .iter()
            .find(|m| m.role == Role::Lead)
            .context("Missing team lead")?;
        let reason = if target.archived {
            Some("parent_archived_or_removed")
        } else if matches!(target.liveness, Liveness::Restorable)
            && matches!(target.state, SessionState::Exited { .. })
        {
            Some("parent_stopped")
        } else if lead.manual_stop {
            Some("parent_cancelled")
        } else if team.paused {
            Some("paused")
        } else {
            None
        };
        let children=team.members.iter().filter(|m|m.role==Role::Teammate).map(|m|json!({"child":m.location,"snapshot":{"status":match m.state{MemberState::Starting=>"not_received",MemberState::Working=>"running",MemberState::Idle=>"completed",MemberState::Failed=>"failed",MemberState::Stopped=>"cancelled",MemberState::ShuttingDown=>"shutting_down",MemberState::Shutdown=>"exited"}},"sequence":m.last_turn})).collect::<Vec<_>>();
        Ok(
            json!({"session":actor,"team":team,"children":children,"paused":reason.is_some(),"reason":reason,"wake_budget":null}),
        )
    }
}
