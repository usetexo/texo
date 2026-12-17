//! Provider-neutral Agent Teams coordinator. SQLite owns tasks/mail; runtimes
//! own idle admission and approvals. No UI, shell injection or reverse credentials.
use super::{Broker, supervision::rpc};
use crate::team_store as store;
use anyhow::{Context, Result, bail, ensure};
use texo_proto::{
    Liveness, SessionId, SessionKind, SessionState,
    broker::{Request, Response},
    teams::*,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{path::Path, sync::Arc, time::Duration};

#[path = "teams/activity.rs"]
mod activity;

type Observed = std::sync::Mutex<std::collections::HashMap<(String, SessionId), Value>>;

impl Broker {
    fn team_root(&self) -> Result<&Path> {
        self.state_path.parent().context("Missing Core root")
    }
    pub(super) fn local_team(&self, actor: &SessionId) -> Result<Option<Team>> {
        let db = store::open(self.team_root()?)?;
        store::resolve(db.lock().connection(), actor, None)
    }
    pub(super) async fn team_follow(&self, parent: SessionId, child: Location) -> Result<()> {
        self.team_action(Control {
            actor: parent.clone(),
            team: None,
            request_id: format!("team-{parent}"),
            command: Action::Create,
        })
        .await?;
        let team = self.local_team(&parent)?.context("Team missing")?;
        ensure!(
            team.lead == parent,
            "Only the team lead can spawn teammates; nested teams are not supported"
        );
        let already = team.members.iter().any(|m| m.location == child);
        let name = format!("member-{}", child.session);
        if already {
            let db = store::open(self.team_root()?)?;
            let resource =
                store::get::<Value>(db.lock().connection(), &format!("resources:{}", team.id), &name)?
                    .context("Incomplete member identity; retry the original add request")?;
            if let Some(remote) = &child.remote {
                self.bind_worker(&team, &child, remote, &resource).await?;
            }
        } else {
            self.team_action(Control {
                actor: parent,
                team: Some(team.id.clone()),
                request_id: format!("join-{}", child.session),
                command: Action::AddMember {
                    name,
                    location: child,
                },
            })
            .await?;
        }
        Ok(())
    }
    async fn bind_worker(
        &self,
        team: &Team,
        child: &Location,
        remote: &str,
        resource: &Value,
    ) -> Result<()> {
        let replies = rpc(
            self.team_root()?,
            remote,
            vec![
                Request::CreationScope,
                Request::AgentTeamRelay {
                    command: Relay::Bind {
                        team: team.id.clone(),
                        epoch: team.epoch.clone(),
                        session: child.session.clone(),
                        lead: team.lead.clone(),
                        coordinator: self.creation_scope()?,
                    },
                },
            ],
            Some(resource),
        )
        .await?;
        ensure!(
            replies.len() == 2,
            "Worker route now points to a different Core; rebind explicitly"
        );
        Ok(())
    }
    async fn register_team_member(&self, control: Control) -> Result<Value> {
        let team = self
            .local_team(&control.actor)?
            .context("Create the team first")?;
        ensure!(
            team.lead == control.actor,
            "Only the lead can add teammates"
        );
        let Action::AddMember { name, location } = &control.command else {
            bail!("Expected member registration")
        };
        let resource = if let Some(remote) = &location.remote {
            let replies = rpc(
                self.team_root()?,
                remote,
                vec![Request::CreationScope, Request::Hello],
                None,
            )
            .await?;
            let Response::CreationScope { scope } = &replies[0] else {
                bail!("Worker lacks Core identity")
            };
            let Response::Hello { features, .. } = &replies[1] else {
                bail!("Worker lacks feature handshake")
            };
            ensure!(
                features.iter().any(|f| f == "agent_teams"),
                "Worker Core must be upgraded before joining a team"
            );
            serde_json::to_value(scope)?
        } else {
            let target = self
                .lock()
                .sessions()
                .iter()
                .find(|s| s.id == location.session)
                .cloned()
                .context("Member session missing")?;
            ensure!(
                matches!(target.kind, SessionKind::AgentStream { .. }),
                "Member must be a native agent session"
            );
            Value::Null
        };
        let db = store::open(self.team_root()?)?;
        if let Some(old) =
            store::get::<Value>(db.lock().connection(), &format!("resources:{}", team.id), name)?
        {
            ensure!(
                old == resource,
                "Worker route changed; refusing to rebind a registered name"
            );
        }
        let result = store::control(self.team_root()?, control.clone())?;
        db.transaction(|tx| store::put(tx, &format!("resources:{}", team.id), name, &resource))?;
        drop(db);
        self.team_wake.notify_one();
        if let Some(remote) = &location.remote {
            self.bind_worker(&team, location, remote, &resource).await?;
        }
        Ok(result)
    }
    pub(super) async fn team_action(&self, control: Control) -> Result<Value> {
        let mutation = !control.command.read_only();
        let result = self.apply_team_action(control).await;
        if mutation {
            // Partial operations (e.g. preparing a gate) can commit before
            // their final runtime RPC fails. data_version filters no-op wakes.
            self.team_wake.notify_one();
        }
        result
    }

    async fn apply_team_action(&self, control: Control) -> Result<Value> {
        let root = self.team_root()?.to_owned();
        let actor = self
            .lock()
            .sessions()
            .iter()
            .find(|s| s.id == control.actor)
            .cloned()
            .context("Team actor session not found on this Core")?;
        ensure!(
            matches!(actor.kind, SessionKind::AgentStream { .. }),
            "Only native agent sessions can join teams"
        );
        let binding = store::get::<Value>(
            store::open(&root)?.lock().connection(),
            "bindings",
            control.actor.as_str(),
        )?;
        ensure!(
            !matches!(control.command, Action::SetPlanGate { .. }),
            "Plan policy must come from the runtime coordinator"
        );
        if let Some(binding) = binding {
            if binding["ended"] == true {
                if matches!(control.command, Action::Status) {
                    return Ok(
                        json!({"team":binding["team"],"ended":true,"coordinator":binding["coordinator"],"tasks_retained":true}),
                    );
                }
                bail!(
                    "Team has ended; its task list remains on coordinator {}",
                    binding["coordinator"]
                );
            }

            ensure!(
                control
                    .team
                    .as_ref()
                    .is_none_or(|t| Some(t.as_str()) == binding["team"].as_str()),
                "Actor belongs to a different team"
            );
            ensure!(
                !matches!(
                    control.command,
                    Action::Create
                        | Action::AddMember { .. }
                        | Action::RequirePlanApproval { .. }
                        | Action::SetPlanGate { .. }
                        | Action::Close
                ),
                "Teammates cannot spawn nested teams or manage the lead"
            );
            let key = format!(
                "{}:{}:{}",
                binding["epoch"].as_str().unwrap_or(""),
                control.actor,
                control.request_id
            );
            store::open(&root)?.transaction(|db| {
                if let Some(old) = store::get::<Value>(db, "relay_ops", &key)? {
                    ensure!(
                        old["control"] == serde_json::to_value(&control)?,
                        "Same operation ID has different contents"
                    );
                } else {
                    store::put(
                        db,
                        "relay_ops",
                        &key,
                        &json!({"team":binding["team"],"epoch":binding["epoch"],"control":control}),
                    )?;
                }
                Ok(())
            })?;
            // This waits for the trusted coordinator to collect the operation;
            // timeout keeps the same durable request, never invents a new one.
            let until = tokio::time::Instant::now() + Duration::from_secs(25);
            let mut receipts = self.team_receipts.subscribe();
            let mut database = activity::Database::default();
            loop {
                let result = if database.changed(&root, activity::TEAMS)? {
                    database.store().map(|store| store::get::<RelayReply>(
                        store.lock().connection(), "relay_results", &key
                    )).transpose()?.flatten()
                } else { None };
                if let Some(reply) = result {
                    if let Some(error) = reply.error {
                        bail!("{error}")
                    }
                    return reply.result.context("Missing coordinator result");
                }
                if tokio::time::Instant::now() >= until {
                    bail!(
                        "Coordinator result pending; retry this same request ID: {}",
                        control.request_id
                    )
                }
                tokio::select! {
                    _ = receipts.changed() => {},
                    _ = tokio::time::sleep_until(until.min(tokio::time::Instant::now() + Duration::from_secs(1))) => {},
                }
            }
        }
        if let Some(id) = control.team.as_deref() {
            let team: Team = store::get(store::open(&root)?.lock().connection(), "teams", id)?
                .context("Team not found")?;
            ensure!(
                team.members
                    .iter()
                    .any(|m| m.location.session == control.actor && m.location.remote.is_none()),
                "Actor is not a local member of this team; remote operations require the verified worker binding"
            );
        }
        if let Action::RequirePlanApproval { to } = &control.command {
            let team = self
                .local_team(&control.actor)?
                .context("Create the team first")?;
            ensure!(
                team.lead == control.actor,
                "Only the lead can require plan approval"
            );
            let target = team
                .members
                .iter()
                .find(|m| m.name == *to || m.location.session.as_str() == to)
                .context("Unknown teammate")?;
            if target.plan_gate.as_ref().is_some_and(|gate| gate.approved) {
                return Ok(json!({"plan_required":true,"approved":true}));
            }
            let current = self
                .team_query(
                    &team,
                    target,
                    texo_proto::agent_session::Action::Read { request_id: None },
                )
                .await?;
            let provider = current["agent"]
                .as_str()
                .context("Member runtime not ready; retry this existing session")?;
            let restore_mode = current["permission_mode_current"]
                .as_str()
                .context("Member permission mode is not confirmed")?;
            let gate = target.plan_gate.clone().unwrap_or(PlanGate {
                provider: provider.into(),
                restore_mode: restore_mode.into(),
                approved: false,
                restored: false,
                policy_sequence: None,
                policy_changed: false,
            });
            ensure!(
                gate.provider == provider,
                "Member provider changed while preparing a plan"
            );
            ensure!(
                current["accepted"] != true
                    || (current["finished"] == true
                        && current["pending"].as_array().is_none_or(Vec::is_empty)),
                "Wait for the current turn and approvals before requiring a plan"
            );
            let plan_mode = planning_mode(provider, restore_mode).context(
                "Current native policy cannot be replayed exactly; planning mode was not changed",
            )?;
            if target.plan_gate.is_none() {
                store::control(
                    &root,
                    Control {
                        command: Action::SetPlanGate {
                            to: to.clone(),
                            gate,
                        },
                        ..control.clone()
                    },
                )?;
                self.team_wake.notify_one();
            }
            let applied = self
                .team_query(
                    &team,
                    target,
                    texo_proto::agent_session::Action::SelectPermissionMode {
                        mode: plan_mode.into(),
                    },
                )
                .await?;
            ensure!(
                applied["configured"] == true,
                "Planning mode not confirmed; task must not start"
            );
            store::open(&root)?.transaction(|db| {
                let mut saved: Team = store::get(db, "teams", &team.id)?.context("Team missing")?;
                let gate = saved
                    .members
                    .iter_mut()
                    .find(|m| m.location == target.location)
                    .and_then(|m| m.plan_gate.as_mut())
                    .context("Plan gate missing")?;
                gate.policy_sequence = applied["policy_sequence"].as_u64();
                ensure!(
                    gate.policy_sequence.is_some(),
                    "Runtime did not confirm planning policy version"
                );
                saved.revision += 1;
                store::put(db, "teams", &team.id, &saved)
            })?;
            return Ok(json!({"plan_required":true,"planning_mode":plan_mode}));
        }
        if matches!(control.command, Action::AddMember { .. }) {
            return self.register_team_member(control).await;
        }
        tokio::task::spawn_blocking(move || store::control(&root, control)).await?
    }
    pub(super) fn team_relay(&self, command: Relay) -> Result<Value> {
        let db = store::open(self.team_root()?)?;
        let receipt = matches!(command, Relay::End { .. } | Relay::Commit { .. });
        db.transaction(|tx|match command {
            Relay::Bind{team,epoch,session,lead,coordinator}=> {
                ensure!(team==format!("session-{lead}") && !epoch.is_empty() && !coordinator.is_empty(),"Invalid coordinator binding");
                let target=self.lock().sessions().iter().find(|s|s.id==session).cloned().context("Worker session missing")?;
                ensure!(matches!(target.kind,SessionKind::AgentStream{..}),"Worker must be a native agent session");
                ensure!(store::resolve(tx,&session,None)?.is_none(),"Worker already belongs to a local team");
                let binding=json!({"team":team,"epoch":epoch,"lead":lead,"coordinator":coordinator});
                if let Some(old)=store::get::<Value>(tx,"bindings",session.as_str())?{ensure!(old==binding,"Worker binding changed; refusing name/route rebinding");}
                store::put(tx,"bindings",session.as_str(),&binding)?;Ok(json!({"bound":true}))
            }
            Relay::Drain{team,epoch}=> {
                let mut ops=texo_storage::rows(tx,"relay_ops")?.into_iter().map(|(key,raw)|Ok((key,serde_json::from_slice::<Value>(&raw)?))).collect::<Result<Vec<_>>>()?;
                ops.retain(|(key,v)|v["team"]==team && v["epoch"]==epoch && store::get::<Value>(tx,"relay_results",key).ok().flatten().is_none());
                ops.truncate(8);Ok(json!({"operations":ops.into_iter().map(|(key,v)|json!({"key":key,"control":v["control"]})).collect::<Vec<_>>()}))
            }
            Relay::End{team,epoch}=>{
                for (id,raw) in texo_storage::rows(tx,"bindings")? {
                    let mut binding:Value=serde_json::from_slice(&raw)?;
                    if binding["team"]==team && binding["epoch"]==epoch {binding["ended"]=json!(true);store::put(tx,"bindings",&id,&binding)?;}
                }
                for (key,raw) in texo_storage::rows(tx,"relay_ops")? {
                    let op:Value=serde_json::from_slice(&raw)?;
                    if op["team"]==team && op["epoch"]==epoch && store::get::<RelayReply>(tx,"relay_results",&key)?.is_none(){store::put(tx,"relay_results",&key,&RelayReply{key:key.clone(),result:None,error:Some("Team has ended; task list retained on the coordinator".into())})?;}
                }
                Ok(json!({"ended":true}))
            }
            Relay::Commit{team,epoch,replies}=> {
                ensure!(replies.len()<=8,"Relay batch too large");
                for reply in replies {let op:Value=store::get(tx,"relay_ops",&reply.key)?.context("Unknown relay operation")?;
                    ensure!(op["team"]==team && op["epoch"]==epoch,"Relay response belongs to a different team incarnation");
                    if let Some(old)=store::get::<RelayReply>(tx,"relay_results",&reply.key)?{ensure!(serde_json::to_value(old)?==serde_json::to_value(&reply)?,"Conflicting relay receipt; original result retained");}else{store::put(tx,"relay_results",&reply.key,&reply)?;}}
                Ok(json!({"committed":true}))
            }
        }).inspect(|_| {
            if receipt { self.team_receipts.send_replace(()); }
        })
    }

    pub(super) async fn run_teams(self: Arc<Self>) {
        let Ok(root) = self.team_root() else { return };
        let mut watcher = None;
        let mut teams_db = activity::Database::default();
        let mut legacy = activity::Database::default();
        let mut roster = Vec::new();
        let observations = Observed::default();
        let mut reload = true;
        let mut migrate = true;
        let mut sessions = self.events.subscribe();
        let mut missing_session = false;
        let active_interval = Duration::from_secs(2);
        let mut idle_delay = active_interval;
        let mut next_runtime = tokio::time::Instant::now();
        loop {
            #[cfg(test)]
            self.team_passes.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            if watcher.is_none() {
                watcher = activity::watch(root, self.team_wake.clone()).ok();
            }
            let pass: Result<()> = async {
                migrate |= legacy.changed(root, activity::LEGACY)?;
                if migrate {
                    missing_session = self.migrate_legacy_teams().await?;
                    migrate = false;
                }
                reload |= teams_db.changed(root, activity::TEAMS)?;
                if reload {
                    roster = match teams_db.store() {
                        Some(db) => {
                            let rows = store::all::<Team>(db.lock().connection(), "teams")?;
                            #[cfg(test)]
                            self.team_scans.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                            rows
                        }
                        None => Vec::new(),
                    };
                    observations.lock().unwrap().clear();
                }
                if reload || tokio::time::Instant::now() >= next_runtime {
                    self.reconcile_teams(&mut roster, &observations).await?;
                    next_runtime = tokio::time::Instant::now() + active_interval;
                }
                reload = false;
                Ok(())
            }.await;
            if let Err(error) = pass {
                tracing::warn!(%error, "Agent Teams reconciliation deferred");
                tokio::time::sleep(active_interval).await;
                continue;
            }
            let now = tokio::time::Instant::now();
            let deadline = if watcher.is_none() {
                now + active_interval
            } else if roster.is_empty() {
                idle_delay = (idle_delay * 2).min(Duration::from_secs(30));
                now + idle_delay
            } else {
                idle_delay = active_interval;
                next_runtime
            };
            loop {
                tokio::select! {
                    _ = self.team_wake.notified() => break,
                    _ = tokio::time::sleep_until(deadline) => break,
                    event = sessions.recv(), if missing_session => {
                        if matches!(event, Ok(texo_proto::broker::Event::SessionAdded { .. }) |
                            Err(tokio::sync::broadcast::error::RecvError::Lagged(_))) {
                            migrate = true;
                            break;
                        }
                    }
                }
            }
        }
    }
    async fn team_query(
        &self,
        team: &Team,
        member: &Member,
        action: texo_proto::agent_session::Action,
    ) -> Result<Value> {
        if let Some(remote) = &member.location.remote {
            let db = store::open(self.team_root()?)?;
            let resource = store::get::<Value>(
                db.lock().connection(),
                &format!("resources:{}", team.id),
                &member.name,
            )?
            .context("Worker identity not confirmed; repeat follow for this existing session")?;
            let replies = rpc(
                self.team_root()?,
                remote,
                vec![
                    Request::CreationScope,
                    Request::AgentSession {
                        session: member.location.session.clone(),
                        control: action,
                    },
                ],
                Some(&resource),
            )
            .await?;
            ensure!(replies.len() == 2, "Worker Core identity changed");
            let Response::AgentSession { result } = &replies[1] else {
                bail!("Worker lacks agent session control")
            };
            Ok(result.clone())
        } else {
            let target = self
                .lock()
                .sessions()
                .iter()
                .find(|s| s.id == member.location.session)
                .cloned()
                .context("Member session removed")?;
            if matches!(action, texo_proto::agent_session::Action::Observe) {
                let mut result = self.observe_session(&target.id).await?;
                if target.archived {
                    result["status"] = json!("archived");
                } else if matches!(target.liveness, Liveness::Restorable)
                    && matches!(target.state, SessionState::Exited { .. })
                {
                    result["status"] = json!("interrupted");
                }
                Ok(result)
            } else {
                let socket = self.host_socket(&target.id).ok();
                crate::agent_control::run(
                    self.team_root()?,
                    &target.id,
                    socket.as_deref(),
                    &self.agent_history,
                    &self.agent_sending,
                    action,
                )
                .await
            }
        }
    }
    async fn migrate_legacy_teams(&self) -> Result<bool> {
        let root = self.team_root()?;
        if !root.join("session-supervision.sqlite3").exists() {
            return Ok(false);
        }
        let old = store::open_database(root, activity::LEGACY)?;
        let rows = store::all::<Value>(old.lock().connection(), "parents")?;
        drop(old);
        let mut missing_session = false;
        let mut deferred = None;
        for saved in rows {
            let actor: SessionId = serde_json::from_value(saved["session"].clone())?;
            if self.local_team(&actor)?.is_some() {
                continue;
            }
            let target = self
                .lock()
                .sessions()
                .iter()
                .find(|s| s.id == actor)
                .cloned();
            if target.is_none() {
                missing_session = true;
                continue;
            }
            let create = Control {
                actor: actor.clone(),
                team: None,
                request_id: format!("migrate-{actor}"),
                command: Action::Create,
            };
            if let Err(error) = self.team_action(create).await {
                deferred = Some(error);
                continue;
            }
            // Imports are paused until explicitly resumed; no historical goal
            // is re-awakened merely because the app was upgraded.
            self.team_action(Control {
                actor: actor.clone(),
                team: None,
                request_id: format!("migrate-pause-{actor}"),
                command: Action::Pause,
            })
            .await?;
            for watch in saved["children"].as_array().into_iter().flatten() {
                let child: Location = serde_json::from_value(watch["child"].clone())?;
                let name = format!("member-{}", child.session);
                let added = store::control(
                    root,
                    Control {
                        actor: actor.clone(),
                        team: None,
                        request_id: format!("import-{}", child.session),
                        command: Action::AddMember {
                            name: name.clone(),
                            location: child.clone(),
                        },
                    },
                );
                if added.is_ok() {
                    store::open(root)?.transaction(|db| {
                        let mut team =
                            store::resolve(db, &actor, None)?.context("Imported team missing")?;
                        store::put(
                            db,
                            &format!("resources:{}", team.id),
                            &name,
                            &watch["resource"],
                        )?;
                        if watch["notice"].is_null() {
                            let member = team
                                .members
                                .iter_mut()
                                .find(|m| m.name == name)
                                .context("Imported member missing")?;
                            member.last_turn = watch["snapshot"]["sequence"].as_u64().unwrap_or(0);
                            member.last_epoch =
                                watch["snapshot"]["epoch"].as_str().unwrap_or("").into();
                            store::put(db, "teams", &team.id, &team)?;
                        }
                        Ok(())
                    })?;
                }
            }
        }
        if let Some(error) = deferred { return Err(error); }
        Ok(missing_session)
    }

    async fn reconcile_teams(&self, roster: &mut Vec<Team>, observations: &Observed) -> Result<()> {
        let root = self.team_root()?;
        // Closed teams leave the working set once all workers confirm End.
        let mut complete = std::collections::HashSet::new();
        for team in roster.iter() {
            if !team.active {
                let mut ended = true;
                for member in team.members.iter().filter(|m| m.location.remote.is_some()) {
                    if store::get::<bool>(
                        store::open(root)?.lock().connection(),
                        &format!("ended:{}", team.id),
                        &member.name,
                    )?
                    .unwrap_or(false)
                    {
                        continue;
                    }
                    let remote = member.location.remote.as_ref().unwrap();
                    let resource = store::get::<Value>(
                        store::open(root)?.lock().connection(),
                        &format!("resources:{}", team.id),
                        &member.name,
                    )?;
                    if rpc(
                        root,
                        remote,
                        vec![
                            Request::CreationScope,
                            Request::AgentTeamRelay {
                                command: Relay::End {
                                    team: team.id.clone(),
                                    epoch: team.epoch.clone(),
                                },
                            },
                        ],
                        resource.as_ref(),
                    )
                    .await.is_ok_and(|replies|replies.len()==2 && matches!(&replies[1],Response::AgentTeam{result} if result["ended"]==true))
                    {
                        store::open(root)?.transaction(|db| {
                            store::put(db, &format!("ended:{}", team.id), &member.name, &true)
                        })?;
                    } else { ended = false; }
                }
                if ended { complete.insert(team.id.clone()); }
                continue;
            }
            // Batching bounds IO, not the roster size or lifetime team activity.
            let cursor = {
                let mut cursors = self
                    .supervision_cursor
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                let at = cursors.entry(team.lead.clone()).or_default();
                let start = *at;
                *at = (*at + 8) % team.members.len();
                start
            };
            let members = team
                .members
                .iter()
                .cycle()
                .skip(cursor)
                .take(team.members.len().min(8))
                .cloned()
                .collect::<Vec<_>>();
            let mut calls = std::pin::pin!(async {
                let a = async {
                    for member in members.iter().step_by(2) {
                        if let Err(e) = self.reconcile_member(team, member, observations).await {
                            tracing::debug!(member=%member.name,error=%e,"team member deferred");
                        }
                    }
                };
                let b = async {
                    for member in members.iter().skip(1).step_by(2) {
                        if let Err(e) = self.reconcile_member(team, member, observations).await {
                            tracing::debug!(member=%member.name,error=%e,"team member deferred");
                        }
                    }
                };
                tokio::join!(a, b);
            });
            calls.as_mut().await;
        }
        roster.retain(|team| !complete.contains(&team.id));
        Ok(())
    }
    #[cfg(test)]
    async fn team_member_tick(&self, team: &Team, member: &Member) -> Result<()> {
        self.reconcile_member(team, member, &Observed::default()).await
    }

    async fn reconcile_member(&self, team: &Team, member: &Member, observations: &Observed) -> Result<()> {
        let root = self.team_root()?;
        if let Some(remote) = &member.location.remote {
            let resource = store::get::<Value>(
                store::open(root)?.lock().connection(),
                &format!("resources:{}", team.id),
                &member.name,
            )?
            .context("Missing worker identity")?;
            self.bind_worker(team, &member.location, remote, &resource)
                .await?;
            let replies = rpc(
                root,
                remote,
                vec![
                    Request::CreationScope,
                    Request::AgentTeamRelay {
                        command: Relay::Drain {
                            team: team.id.clone(),
                            epoch: team.epoch.clone(),
                        },
                    },
                ],
                Some(&resource),
            )
            .await?;
            ensure!(replies.len() == 2, "Worker identity changed");
            let Response::AgentTeam { result } = &replies[1] else {
                bail!("Worker lacks team relay")
            };
            let mut replies_out = vec![];
            for op in result["operations"].as_array().into_iter().flatten() {
                let control: Control = serde_json::from_value(op["control"].clone())?;
                let applied = if matches!(
                    control.command,
                    Action::SetPlanGate { .. } | Action::RequirePlanApproval { .. }
                ) {
                    Err(anyhow::anyhow!("Worker cannot set team permission policy"))
                } else if team.members.iter().any(|m| {
                    m.location.remote.as_ref() == Some(remote)
                        && m.location.session == control.actor
                }) && control.team.as_ref().is_none_or(|t| t == &team.id)
                {
                    store::control(
                        root,
                        Control {
                            team: Some(team.id.clone()),
                            ..control
                        },
                    )
                } else {
                    Err(anyhow::anyhow!(
                        "Relay actor is not a member on this worker"
                    ))
                };
                replies_out.push(RelayReply {
                    key: op["key"].as_str().context("Missing relay key")?.into(),
                    result: applied.as_ref().ok().cloned(),
                    error: applied.err().map(|e| e.to_string()),
                });
            }
            if !replies_out.is_empty() {
                rpc(
                    root,
                    remote,
                    vec![
                        Request::CreationScope,
                        Request::AgentTeamRelay {
                            command: Relay::Commit {
                                team: team.id.clone(),
                                epoch: team.epoch.clone(),
                                replies: replies_out,
                            },
                        },
                    ],
                    Some(&resource),
                )
                .await?;
            }
        }
        let mut snapshot = self
            .team_query(team, member, texo_proto::agent_session::Action::Observe)
            .await?;
        if snapshot["session_archived"] == true {
            snapshot["status"] = json!("archived");
        } else if snapshot["session_exited"] == true {
            snapshot["status"] = json!("interrupted");
        }
        let key = (team.id.clone(), member.location.session.clone());
        if observations.lock().unwrap().get(&key) == Some(&snapshot) {
            return Ok(());
        }
        if matches!(
            member.state,
            MemberState::ShuttingDown | MemberState::Shutdown
        ) {
            if snapshot["finished"] == true
                && snapshot["pending"].as_array().is_none_or(Vec::is_empty)
                && snapshot["status"] != "background"
            {
                // Admission is atomic in the runtime. A prompt or approval
                // racing this Observe makes the exit defer instead of killing it.
                let request_id = format!(
                    "exit-{:x}",
                    Sha256::digest(format!("{}:{}:{}", team.id, team.epoch, member.name))
                )[..53]
                    .to_owned();
                let exit = self
                    .team_query(
                        team,
                        member,
                        texo_proto::agent_session::Action::TeamExit {
                            request_id,
                            after_sequence: snapshot["journal_sequence"].as_u64().unwrap_or(0),
                        },
                    )
                    .await?;
                if exit["status"] != "exited" {
                    return Ok(());
                }
                store::open(root)?.transaction(|db| {
                    let mut latest: Team =
                        store::get(db, "teams", &team.id)?.context("Team missing")?;
                    if latest.epoch == team.epoch {
                        let m = latest
                            .members
                            .iter_mut()
                            .find(|m| m.location == member.location)
                            .context("Member missing")?;
                        if m.state != MemberState::Shutdown {
                            m.state = MemberState::Shutdown;
                            latest.revision += 1;
                            store::put(db, "teams", &team.id, &latest)?;
                        }
                    }
                    Ok(())
                })?;
            }
            return Ok(());
        }
        let finished = matches!(
            snapshot["status"].as_str(),
            Some("completed" | "incomplete" | "failed")
        );
        let result = if member.role == Role::Teammate
            && finished
            && (snapshot["sequence"].as_u64().unwrap_or(0) > member.last_turn
                || snapshot["epoch"].as_str().unwrap_or("") != member.last_epoch)
        {
            Some(
                self.team_query(
                    team,
                    member,
                    texo_proto::agent_session::Action::Read {
                        request_id: snapshot["request_id"].as_str().map(str::to_owned),
                    },
                )
                .await?,
            )
        } else {
            None
        };
        store::observe(
            root,
            &team.id,
            &team.epoch,
            &member.location.session,
            &snapshot,
            result.as_ref(),
        )?;
        // A racing Read may belong to a newer journal turn. Keep retrying
        // until observe has consumed the matching result.
        let observed_turn = result.as_ref().is_none_or(|v|
            v["epoch"] == snapshot["epoch"] && v["sequence"] == snapshot["sequence"]);
        let current: Team = store::get(store::open(root)?.lock().connection(), "teams", &team.id)?
            .context("Team missing")?;
        let member = current
            .members
            .iter()
            .find(|m| m.location == member.location)
            .context("Member removed")?;
        if current.paused
            || member.manual_stop
            || matches!(
                member.state,
                MemberState::ShuttingDown | MemberState::Shutdown
            )
            || !finished
            || snapshot["pending"]
                .as_array()
                .is_some_and(|p| !p.is_empty())
        {
            if observed_turn {
                observations.lock().unwrap().insert(key, snapshot);
            }
            return Ok(());
        }
        if let Some(gate) = &member.plan_gate {
            if gate.approved && !gate.restored {
                ensure!(
                    snapshot["agent"] == gate.provider,
                    "Runtime provider changed while waiting for a plan"
                );
                let policy_changed = gate
                    .policy_sequence
                    .is_none_or(|seq| snapshot["permission_sequence"].as_u64() != Some(seq));
                if !policy_changed {
                    let applied = self
                        .team_query(
                            &current,
                            member,
                            texo_proto::agent_session::Action::RestoreTeamPermissions {
                                mode: gate.restore_mode.clone(),
                                after_sequence: snapshot["journal_sequence"].as_u64().unwrap_or(0),
                            },
                        )
                        .await?;
                    if applied["configured"] != true {
                        return Ok(());
                    }
                }
                store::open(root)?.transaction(|db| {
                    let mut saved: Team =
                        store::get(db, "teams", &team.id)?.context("Team missing")?;
                    if saved.epoch == team.epoch {
                        let m = saved
                            .members
                            .iter_mut()
                            .find(|m| m.location == member.location)
                            .context("Member missing")?;
                        if let Some(gate) = &mut m.plan_gate {
                            gate.restored = true;
                            gate.policy_changed = policy_changed;
                        }
                        saved.revision += 1;
                        store::put(db, "teams", &team.id, &saved)?;
                    }
                    Ok(())
                })?;
                return Ok(());
            }
        }
        let mut messages = store::all::<Message>(
            store::open(root)?.lock().connection(),
            &format!("messages:{}", team.id),
        )?;
        messages.retain(|m| {
            m.epoch == team.epoch
                && m.recipient_session == member.location.session
                && matches!(m.delivery.as_str(), "queued" | "unknown")
        });
        messages.sort_by_key(|m| {
            m.id.strip_prefix("msg-")
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(0)
        });
        if let Some(first) = messages.first() {
            if first.delivery == "unknown" {
                let fallback = format!(
                    "team-{:x}",
                    Sha256::digest(format!("{}:{}:{}", team.id, team.epoch, first.id))
                )[..53]
                    .to_owned();
                let id = first.delivery_request_id.clone().unwrap_or(fallback);
                let batch_ids: Vec<String> = if first.delivery_request_id.is_some() {
                    messages
                        .iter()
                        .filter(|m| {
                            m.delivery == "unknown"
                                && m.delivery_request_id == first.delivery_request_id
                        })
                        .map(|m| m.id.clone())
                        .collect()
                } else {
                    vec![first.id.clone()]
                };
                let response = self
                    .team_query(
                        team,
                        member,
                        texo_proto::agent_session::Action::Read {
                            request_id: Some(id),
                        },
                    )
                    .await?;
                if response["accepted"] == true {
                    store::mark_delivery_batch(
                        root,
                        &team.id,
                        &team.epoch,
                        &batch_ids,
                        None,
                        "received",
                    )?;
                } else if response["status"] == "deferred" {
                    store::mark_delivery_batch(
                        root,
                        &team.id,
                        &team.epoch,
                        &batch_ids,
                        None,
                        "queued",
                    )?;
                }
            } else {
                let mut batch = Vec::new();
                for candidate in messages.iter().take_while(|m| m.delivery == "queued") {
                    batch.push(candidate.clone());
                    if store::delivery_batch_text(&batch)?.len() > 128 * 1024 {
                        batch.pop();
                        break;
                    }
                }
                ensure!(!batch.is_empty(), "Queued team message exceeds 128 KiB");
                let batch_ids: Vec<String> = batch.iter().map(|m| m.id.clone()).collect();
                let key = batch_ids.join(",");
                let id = format!(
                    "team-{:x}",
                    Sha256::digest(format!("{}:{}:{}", team.id, team.epoch, key))
                )[..53]
                    .to_owned();
                let response = self
                    .team_query(
                        team,
                        member,
                        texo_proto::agent_session::Action::TeamMessage {
                            request_id: id.clone(),
                            text: store::delivery_batch_text(&batch)?,
                            after_sequence: snapshot["journal_sequence"].as_u64().unwrap_or(0),
                        },
                    )
                    .await?;
                if response["accepted"] == true {
                    store::mark_delivery_batch(
                        root,
                        &team.id,
                        &team.epoch,
                        &batch_ids,
                        None,
                        "received",
                    )?;
                } else if response["status"] == "unknown" {
                    store::mark_delivery_batch(
                        root,
                        &team.id,
                        &team.epoch,
                        &batch_ids,
                        Some(&id),
                        "unknown",
                    )?;
                } else if response["status"] == "deferred" {
                    store::mark_delivery_batch(
                        root,
                        &team.id,
                        &team.epoch,
                        &batch_ids,
                        None,
                        "queued",
                    )?;
                }
            }
            // Only an authoritative deferral may retry; unknown never replays.
        } else if observed_turn {
            observations.lock().unwrap().insert(key, snapshot);
        }
        Ok(())
    }
}

#[cfg(test)]
#[path = "teams/tests.rs"]
mod tests;
