//! One broker owns sessions and their durable operation receipts. No UI registry.
use super::*;
use texo_proto::lifecycle::{Action, Intent, Operation, Receipt, Reply, Status};

fn matches_target(session:&Session,intent:&Intent)->bool {session.id==intent.session&&session.created_at==intent.expected_created}
fn is_agent(session:&Session)->bool {
    crate::git_session::agent(session)
}
fn rejection(session:Option<&Session>,intent:&Intent,operation:&Operation)->Option<&'static str> {
    let Some(s)=session else {return Some("target_missing")};
    if !matches_target(s,intent){return Some("target_replaced");}
    if matches!(s.liveness,Liveness::External{..}){return Some("external_reference");}
    match operation {
        Operation::Close{confirmed_active}=>{
            if is_agent(s){return Some("agent_requires_archive");}
            if matches!(s.kind,SessionKind::Terminal{..}) && matches!(s.state,SessionState::Busy{..}|SessionState::Waiting{..}|SessionState::Scheduled{..}) && !confirmed_active{return Some("confirmation_required");}
        }
        Operation::Rename{title:Some(title)} if texo_proto::model::sanitize_title(title).is_empty()=>return Some("empty_title"),
        Operation::Resume{cols,rows}=>{
            if s.archived{return Some("archived");}
            if !s.kind.needs_host(){return Some("no_host");}
            if cols.is_some_and(|n|n==0)||rows.is_some_and(|n|n==0){return Some("invalid_grid");}
            if matches!(&s.liveness,Liveness::Hosted{socket,..} if crate::state::socket_is_live(socket)){return Some("already_running");}
        }
        _=>{}
    }
    None
}
fn resumed_session(mut session:Session,previous:&SessionState,host:Liveness)->Session {
    session.liveness=host;
    // A new host may report Busy/Waiting before spawn() returns. Its report is
    // newer than the dead snapshot; publishing the host must not reset it.
    if &session.state==previous{session.state=SessionState::Idle;}
    session.host_build=Some(texo_proto::BUILD_SHA.into());session
}
impl Broker {
    fn lifecycle_receipt(&self,id:&str)->Result<Option<Receipt>> {
        let db=crate::state::open_store(&self.state_path)?;
        texo_storage::get(db.connection(),"session_operations",id)?.map(|bytes|serde_json::from_slice(&bytes).map_err(Into::into)).transpose()
    }
    fn lifecycle_read(&self,id:&str,resource:&str)->Result<Response> {
        anyhow::ensure!(self.creation_scope()?==resource,"session operation source changed");
        let receipt=self.lifecycle_receipt(id)?;
        let db=crate::state::open_store(&self.state_path)?;
        let session=if let Some(r)=&receipt {
            texo_storage::get(db.connection(),"sessions",r.intent.session.as_str())?.map(|b|->Result<Option<Session>>{
                // A future session is retained by Workspace but has no Session
                // projection in this version. Preserve its bytes and return the
                // original receipt; malformed JSON still fails closed.
                let raw:serde_json::Value=serde_json::from_slice(&b)?;
                Ok(serde_json::from_value::<Session>(raw).ok().filter(|s|matches_target(s,&r.intent)))
            }).transpose()?.flatten()
        } else {None};
        Ok(Response::SessionLifecycle{value:Reply{resource:resource.into(),receipt,session:session.map(Box::new),pending:vec![]}})
    }
    fn lifecycle_pending(&self,session:&SessionId,created:u64)->Result<Vec<Receipt>> {
        let db=crate::state::open_store(&self.state_path)?;
        let index=format!("{session}:{created}");
        let ids:Vec<String>=texo_storage::get(db.connection(),"pending_session_operations",&index)?.map(|b|serde_json::from_slice(&b)).transpose()?.unwrap_or_default();
        ids.into_iter().map(|id|->Result<_>{let receipt=self.lifecycle_receipt(&id)?.context("pending operation receipt missing")?;anyhow::ensure!(receipt.status==Status::Accepted&&receipt.intent.session==*session&&receipt.intent.expected_created==created,"pending operation index invalid");Ok(receipt)}).collect()
    }
    async fn lifecycle_resume(&self,intent:Intent,operation:Operation,mut receipt:Receipt)->Result<()> {
        let before=self.lock().sessions().iter().find(|s|matches_target(s,&intent)&&!s.archived).cloned().context("resume incarnation changed")?;
        let (kind, restore)=self.restart_plan(&before)?;let prior_state=before.state.clone();
        let Operation::Resume{cols,rows}=operation else{unreachable!()};
        let target=intent.session.clone();
        let birth=self.host_birth(&before)?;
        let spawned=tokio::task::spawn_blocking(move||hosts::spawn(&target,&kind,(cols.unwrap_or(hosts::DEFAULT_COLS),rows.unwrap_or(hosts::DEFAULT_ROWS)),birth,restore)).await??;
        let _saving=self.saving.lock().await;let workspace=self.workspace.clone();let path=self.state_path.clone();
        receipt.status=Status::Ready;
        tokio::task::spawn_blocking(move||->Result<()>{
            let mut ws=workspace.lock().unwrap_or_else(|e|e.into_inner());
            let Some(session)=ws.sessions().iter().find(|s|matches_target(s,&intent)&&!s.archived).cloned() else{hosts::terminate(&spawned);anyhow::bail!("resume incarnation changed after spawn")};
            let session=resumed_session(session,&prior_state,spawned);
            // If this transaction fails, memory remains old and the accepted
            // receipt stays query-only; no inference from a matching state.
            ws.commit_operation(&path,&intent.session,Some(session),&intent.request_id,&serde_json::to_vec(&receipt)?)
        }).await?
    }
    async fn lifecycle_commit(&self,intent:Intent,operation:Operation,finish:bool)->Result<Receipt> {
        let _saving=self.saving.lock().await;
        let workspace=self.workspace.clone();let path=self.state_path.clone();
        tokio::task::spawn_blocking(move||->Result<Receipt>{
            let mut ws=workspace.lock().unwrap_or_else(|e|e.into_inner());
            let before=ws.sessions().iter().find(|s|s.id==intent.session).cloned();
            if finish {anyhow::ensure!(before.as_ref().is_some_and(|s|matches_target(s,&intent)),"session operation target changed after acceptance");}
            let rejected=if finish{None}else{rejection(before.as_ref(),&intent,&operation)};
            let needs_effect=!finish&&rejected.is_none()&&(matches!(operation,Operation::Resume{..})||matches!((&operation,before.as_ref().map(|s|&s.liveness)),(Operation::Close{..},Some(Liveness::Hosted{socket,..})) if crate::state::socket_is_live(socket)));
            let receipt=Receipt{intent:intent.clone(),operation:operation.clone(),status:if rejected.is_some(){Status::Rejected}else if needs_effect{Status::Accepted}else{Status::Ready},reason:rejected.map(str::to_owned),prior_host:if matches!(operation,Operation::Resume{..}){before.as_ref().map(|s|s.liveness.clone())}else{None}};
            let mut after=before;
            if receipt.status==Status::Ready {
                match &operation {
                    Operation::Close{..}=>after=None,
                    Operation::Rename{title}=>if let Some(s)=&mut after{match title{Some(t)=>{s.title=texo_proto::model::sanitize_title(t);s.renamed=true;},None=>{s.title=Workspace::default_title(&s.kind);s.renamed=false;}}},
                    Operation::Acknowledge=>if let Some(s)=&mut after{s.state.acknowledge_on_open();},
                    Operation::Resume{..}=>{}
                }
            }
            ws.commit_operation(&path,&intent.session,after,&intent.request_id,&serde_json::to_vec(&receipt)?)?;
            Ok(receipt)
        }).await?
    }
    pub(super) async fn lifecycle(&self,control:Action)->Result<Response> {
        match control {
            Action::Inspect{session,expected_created,resource}=>{
                let actual=self.creation_scope()?;
                anyhow::ensure!(resource.as_ref().is_none_or(|r|*r==actual),"session operation source changed");
                let snapshot=self.lock().sessions().iter().find(|s|s.id==session&&s.created_at==expected_created).cloned();
                Ok(Response::SessionLifecycle{value:Reply{resource:actual,receipt:None,session:snapshot.map(Box::new),pending:self.lifecycle_pending(&session,expected_created)?}})
            }
            Action::Query{request_id,resource}=>self.lifecycle_read(&request_id,&resource),
            Action::Apply{intent,operation}=>{
                anyhow::ensure!(intent.valid()&&self.creation_scope()?==intent.resource,"invalid session operation source or intent");
                // Same gate order as reliable creation/legacy close; an original
                // incarnation cannot disappear/restart halfway through its operation.
                let _creating=self.creating.lock().await;let _restarting=self.restarting.lock().await;
                if let Some(old)=self.lifecycle_receipt(&intent.request_id)? {
                    anyhow::ensure!(old.intent==intent&&old.operation==operation,"session operation request content conflict");
                    return self.lifecycle_read(&intent.request_id,&intent.resource);
                }
                if matches!(operation,Operation::Close{..}|Operation::Resume{..}) && !self.lifecycle_pending(&intent.session,intent.expected_created)?.is_empty(){
                    let receipt=Receipt{intent:intent.clone(),operation:operation.clone(),status:Status::Rejected,reason:Some("pending_operation".into()),prior_host:None};
                    let _saving=self.saving.lock().await;let mut ws=self.lock();let before=ws.sessions().iter().find(|s|s.id==intent.session).cloned();ws.commit_operation(&self.state_path,&intent.session,before,&intent.request_id,&serde_json::to_vec(&receipt)?)?;
                    drop(ws);drop(_saving);return self.lifecycle_read(&intent.request_id,&intent.resource);
                }
                let receipt=self.lifecycle_commit(intent.clone(),operation.clone(),false).await?;
                let initially_ready = receipt.status == Status::Ready;
                if receipt.status==Status::Accepted {
                    match &operation {
                        Operation::Close{..}=>{
                            let target=self.lock().sessions().iter().find(|s|matches_target(s,&intent)).cloned().context("accepted close target changed")?;
                            hosts::terminate(&target.liveness);
                            if let Liveness::Hosted{socket,..}=&target.liveness {
                                for _ in 0..40 {if !crate::state::socket_is_live(socket){break;}tokio::time::sleep(std::time::Duration::from_millis(50)).await;}
                                if crate::state::socket_is_live(socket){return self.lifecycle_read(&intent.request_id,&intent.resource);}
                            }
                            let _ = self.run_delete_cleanup_effects(&intent.session, &target.liveness, false, false).await;
                            self.lifecycle_commit(intent.clone(),operation.clone(),true).await?;
                        }
                        Operation::Resume{..}=>{
                            if self.lifecycle_resume(intent.clone(),operation.clone(),receipt).await.is_err(){return self.lifecycle_read(&intent.request_id,&intent.resource);}
                        }
                        _=>unreachable!()
                    }
                }
                let response=self.lifecycle_read(&intent.request_id,&intent.resource)?;
                if let Response::SessionLifecycle{value}= &response {
                    if value.receipt.as_ref().is_some_and(|r|r.status==Status::Ready) {
                        match &operation {
                            Operation::Close{..}=>{
                                if initially_ready {
                                    let _ = self.run_delete_cleanup_effects(&intent.session, &Liveness::Restorable, false, false).await;
                                }
                                let _=self.events.send(Event::SessionRemoved{session:intent.session});
                            },
                            _=>if let Some(session)=&value.session{let _=self.events.send(Event::SessionChanged{session:session.clone()});},
                        }
                    }
                }
                Ok(response)
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    async fn page(b:&Broker)->Session {
        let Response::Session{session}=b.try_handle(Request::CreateSession{kind:SessionKind::Page{page:"private".into()},title:None,parent:None}).await.unwrap() else{panic!()};*session
    }
    fn intent(b:&Broker,s:&Session)->Intent {Intent{request_id:texo_proto::creation::Intent::new(None,None).request_id,resource:b.creation_scope().unwrap(),session:s.id.clone(),expected_created:s.created_at,origin:None}}
    fn value(r:Response)->Reply {let Response::SessionLifecycle{value}=r else{panic!()};value}
    async fn apply(b:&Broker,i:Intent,o:Operation)->Reply {value(b.lifecycle(Action::Apply{intent:i,operation:o}).await.unwrap())}
    #[tokio::test]
    async fn close_receipt_and_removal_survive_restart_without_killing_replacement() {
        let dir=tempfile::tempdir().unwrap();let path=dir.path().join("state.json");let b=Broker::new(Workspace::default(),path.clone());let s=page(&b).await;let i=intent(&b,&s);
        assert_eq!(apply(&b,i.clone(),Operation::Close{confirmed_active:false}).await.receipt.unwrap().status,Status::Ready);
        assert_eq!(b.session_count(),0);assert!(Workspace::load(&path).unwrap().sessions().is_empty());
        let mut replacement=s.clone();replacement.created_at+=1;replacement.title="replacement".into();b.lock().insert_session(replacement.clone());b.save().await.unwrap();
        let restarted=Broker::new(Workspace::load(&path).unwrap(),path);
        let result=apply(&restarted,i.clone(),Operation::Close{confirmed_active:false}).await;
        assert_eq!(result.receipt.unwrap().status,Status::Ready);assert!(result.session.is_none());assert_eq!(restarted.lock().sessions()[0],replacement);
        let stale=intent(&restarted,&s);let rejected=apply(&restarted,stale,Operation::Close{confirmed_active:false}).await;
        assert_eq!(rejected.receipt.unwrap().reason.as_deref(),Some("target_replaced"));assert_eq!(restarted.session_count(),1);
    }
    #[tokio::test]
    async fn metadata_and_receipt_rollback_together_before_publishing() {
        let dir=tempfile::tempdir().unwrap();let path=dir.path().join("state.json");let b=Broker::new(Workspace::default(),path.clone());let s=page(&b).await;let i=intent(&b,&s);let mut events=b.events.subscribe();
        let db=crate::state::open_store(&path).unwrap();db.connection().execute_batch("CREATE TRIGGER reject_operation BEFORE INSERT ON records WHEN NEW.collection='session_operations' BEGIN SELECT RAISE(ABORT,'private fault'); END;").unwrap();
        assert!(b.lifecycle(Action::Apply{intent:i.clone(),operation:Operation::Rename{title:Some("new".into())}}).await.is_err());
        assert_eq!(b.lock().sessions()[0],s);assert_eq!(Workspace::load(&path).unwrap().sessions()[0],s);assert!(b.lifecycle_receipt(&i.request_id).unwrap().is_none());assert!(events.try_recv().is_err());
        db.connection().execute_batch("DROP TRIGGER reject_operation").unwrap();
        let changed=apply(&b,i.clone(),Operation::Rename{title:Some("new".into())}).await;assert!(changed.session.unwrap().renamed);
        assert_eq!(value(b.lifecycle_read(&i.request_id,&i.resource).unwrap()).receipt.unwrap().status,Status::Ready);
    }
    #[tokio::test]
    async fn acknowledgement_uses_current_reason_and_names_restore_automatic() {
        let dir=tempfile::tempdir().unwrap();let b=Broker::new(Workspace::default(),dir.path().join("state.json"));let s=page(&b).await;
        for why in ["查看结果","批准权限"] {let updated=b.lock().update_session(&s.id,|s|s.state=SessionState::Waiting{why:Some(why.into())});drop(updated);
            let result=apply(&b,intent(&b,&s),Operation::Acknowledge).await.session.unwrap();assert_eq!(matches!(result.state,SessionState::Idle),why=="查看结果");}
        let renamed=apply(&b,intent(&b,&s),Operation::Rename{title:Some("  用户名字  ".into())}).await.session.unwrap();assert_eq!(renamed.title,"用户名字");assert!(renamed.renamed);
        let restored=apply(&b,intent(&b,&s),Operation::Rename{title:None}).await.session.unwrap();assert!(!restored.renamed);assert_eq!(restored.title,"private");
    }
    #[tokio::test]
    async fn opening_stopped_session_persists_idle_after_restart() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("state.json");
        let broker = Broker::new(Workspace::default(), path.clone());
        let session = page(&broker).await;
        broker.try_handle(Request::SetSessionState {
            program_records: None,
            session: session.id.clone(),
            state: SessionState::Waiting { why: Some("已停止".into()) },
            source: Default::default(),
        }).await.unwrap();
        let mut peer = broker.events.subscribe();
        broker.try_handle(Request::AcknowledgeSession { session: session.id.clone() }).await.unwrap();
        assert!(matches!(peer.try_recv().unwrap(), Event::SessionChanged { session: updated }
            if updated.id == session.id && updated.state == SessionState::Idle));
        assert_eq!(broker.lock().sessions()[0].state, SessionState::Idle);
        assert_eq!(Workspace::load(&path).unwrap().sessions()[0].state, SessionState::Idle);
    }
    #[tokio::test]
    async fn confirmation_and_agent_classification_are_rechecked_inside_model() {
        let dir=tempfile::tempdir().unwrap();let b=Broker::new(Workspace::default(),dir.path().join("state.json"));let s=page(&b).await;
        let update=b.lock().update_session(&s.id,|s|{s.kind=SessionKind::Terminal{command:vec!["sh".into()],cwd:dir.path().into(),env:vec![],login:false,tmux:false};s.state=SessionState::Busy{what:None};});drop(update);
        let r=apply(&b,intent(&b,&s),Operation::Close{confirmed_active:false}).await;assert_eq!(r.receipt.unwrap().reason.as_deref(),Some("confirmation_required"));assert_eq!(b.session_count(),1);
        for command in [vec!["codex".into()],vec!["texo".into(),"grok-tui".into()]] {let update=b.lock().update_session(&s.id,|s|{if let SessionKind::Terminal{command:c,..}=&mut s.kind{*c=command;}s.foreground=Some("zsh".into());});drop(update);
            assert_eq!(apply(&b,intent(&b,&s),Operation::Close{confirmed_active:true}).await.receipt.unwrap().reason.as_deref(),Some("agent_requires_archive"));}
    }
    #[tokio::test]
    async fn accepted_operations_never_replay_or_settle_from_matching_values() {
        let dir=tempfile::tempdir().unwrap();let path=dir.path().join("state.json");let b=Broker::new(Workspace::default(),path.clone());let s=page(&b).await;let i=intent(&b,&s);
        let r=Receipt{intent:i.clone(),operation:Operation::Resume{cols:None,rows:None},status:Status::Accepted,reason:None,prior_host:Some(s.liveness.clone())};
        b.lock().commit_operation(&path,&s.id,Some(s.clone()),&i.request_id,&serde_json::to_vec(&r).unwrap()).unwrap();
        let restarted=Broker::new(Workspace::load(&path).unwrap(),path);let result=apply(&restarted,i.clone(),r.operation.clone()).await;
        assert_eq!(result.receipt.unwrap().status,Status::Accepted);assert_eq!(restarted.lock().sessions()[0],s);
        assert!(restarted.lifecycle(Action::Apply{intent:i.clone(),operation:Operation::Rename{title:Some("different".into())}}).await.is_err());
        assert!(restarted.lifecycle_read(&i.request_id,"another-root").is_err());
    }
    #[tokio::test]
    async fn queued_request_null_receipt_is_not_a_rejection() {
        let dir=tempfile::tempdir().unwrap();let b=std::sync::Arc::new(Broker::new(Workspace::default(),dir.path().join("state.json")));let s=page(&b).await;let i=intent(&b,&s);
        let gate=b.creating.lock().await;let cloned=b.clone();let original=i.clone();let task=tokio::spawn(async move{cloned.lifecycle(Action::Apply{intent:original,operation:Operation::Close{confirmed_active:false}}).await});
        tokio::task::yield_now().await;assert!(value(b.lifecycle_read(&i.request_id,&i.resource).unwrap()).receipt.is_none());drop(gate);assert_eq!(value(task.await.unwrap().unwrap()).receipt.unwrap().status,Status::Ready);
    }
    #[tokio::test]
    async fn pending_receipt_is_discovered_and_blocks_new_effectful_ids_after_restart() {
        let dir=tempfile::tempdir().unwrap();let path=dir.path().join("state.json");let b=Broker::new(Workspace::default(),path.clone());let s=page(&b).await;let i=intent(&b,&s);
        let r=Receipt{intent:i.clone(),operation:Operation::Resume{cols:None,rows:None},status:Status::Accepted,reason:None,prior_host:None};
        b.lock().commit_operation(&path,&s.id,Some(s.clone()),&i.request_id,&serde_json::to_vec(&r).unwrap()).unwrap();
        let restarted=Broker::new(Workspace::load(&path).unwrap(),path);
        let inspected=value(restarted.lifecycle(Action::Inspect{session:s.id.clone(),expected_created:s.created_at,resource:Some(i.resource.clone())}).await.unwrap());
        assert_eq!(inspected.pending.len(),1);assert_eq!(inspected.pending[0].intent,i);
        let other=apply(&restarted,intent(&restarted,&s),Operation::Close{confirmed_active:true}).await;
        assert_eq!(other.receipt.unwrap().reason.as_deref(),Some("pending_operation"));assert_eq!(restarted.session_count(),1);
        assert_eq!(restarted.lifecycle_pending(&s.id,s.created_at).unwrap().len(),1);
    }
    #[tokio::test]
    async fn content_creation_checks_original_source_in_creation_gate_and_preserves_request() {
        let dir=tempfile::tempdir().unwrap();let path=dir.path().join("state.json");let b=Broker::new(Workspace::default(),path);let s=page(&b).await;
        let mut creation=texo_proto::creation::Intent::new(None,None);creation.resource=Some(b.creation_scope().unwrap());
        let request=Request::CreateSessionOnce{spawn_fingerprint:None,kind:SessionKind::Web{url:"https://example.invalid/".into(),profile:None,on_host:false,binding_generation:0,metadata_revision:0},title:None,parent:Some(s.id.clone()),source:Some(texo_proto::lifecycle::Target{session:s.id.clone(),expected_created:s.created_at}),creation:creation.clone()};
        let first=b.try_handle(request.clone()).await.unwrap();let Response::Session{session:created}=first else{panic!()};assert_eq!(created.parent,Some(s.id.clone()));
        assert!(matches!(b.lock().update_session(&s.id,|s|s.created_at+=1),crate::state::Update::Changed(_)));b.save().await.unwrap();
        let replay=b.try_handle(request.clone()).await.unwrap();let Response::Session{session:original}=replay else{panic!()};assert_eq!(original.id,created.id);assert_eq!(b.session_count(),2);
        let Request::CreateSessionOnce{kind,title,parent,source,..}=request else{panic!()};creation.request_id=texo_proto::creation::Intent::new(None,None).request_id;
        let refused=b.try_handle(Request::CreateSessionOnce{spawn_fingerprint:None,kind,title,parent,source,creation:creation.clone()}).await.unwrap();let Response::Creation{receipt,session}=refused else{panic!()};assert_eq!(receipt.unwrap().status,"failed");assert!(session.is_none());assert_eq!(b.session_count(),2);
        let queried=b.try_handle(Request::GetCreation{request_id:creation.request_id,resource:creation.resource}).await.unwrap();let Response::Creation{receipt,..}=queried else{panic!()};assert_eq!(receipt.unwrap().status,"failed");
    }

    #[tokio::test]
    async fn publishing_resumed_host_preserves_new_work_reports() {
        let dir=tempfile::tempdir().unwrap();let b=Broker::new(Workspace::default(),dir.path().join("state.json"));let s=page(&b).await;
        let before=SessionState::Exited{code:-1};
        for state in [SessionState::Busy{what:Some("new host report".into())},SessionState::Waiting{why:Some("批准权限".into())}] {
            let mut latest=s.clone();latest.state=state.clone();latest.title="new metadata".into();
            let updated=resumed_session(latest,&before,Liveness::Restorable);assert_eq!(updated.state,state);assert_eq!(updated.title,"new metadata");
        }
        let mut unchanged=s;unchanged.state=before.clone();assert_eq!(resumed_session(unchanged,&before,Liveness::Restorable).state,SessionState::Idle);
    }

    #[tokio::test]
    async fn origin_is_part_of_the_original_durable_request_content() {
        let dir=tempfile::tempdir().unwrap();let path=dir.path().join("state.json");let b=Broker::new(Workspace::default(),path.clone());let s=page(&b).await;let mut i=intent(&b,&s);
        i.origin=Some(texo_proto::lifecycle::Origin{window:Some("window-a".into()),workspace:Some("workspace-a".into()),folder:Some("folder-a".into())});
        let ready=apply(&b,i.clone(),Operation::Rename{title:Some("original title".into())}).await;assert_eq!(ready.receipt.unwrap().intent,i);
        let restarted=Broker::new(Workspace::load(&path).unwrap(),path);assert_eq!(value(restarted.lifecycle_read(&i.request_id,&i.resource).unwrap()).receipt.unwrap().intent,i);
        i.origin.as_mut().unwrap().window=Some("window-b".into());assert!(restarted.lifecycle(Action::Apply{intent:i,operation:Operation::Rename{title:Some("original title".into())}}).await.is_err());assert_eq!(restarted.lock().sessions()[0].title,"original title");
    }

    #[tokio::test]
    async fn rejected_missing_target_never_deletes_a_retained_future_session() {
        let dir=tempfile::tempdir().unwrap();let path=dir.path().join("state.json");let b=Broker::new(Workspace::default(),path.clone());let s=page(&b).await;
        let mut future=serde_json::to_value(&s).unwrap();future["kind"]=serde_json::json!("future_resource");future["future_data"]=serde_json::json!({"preserve":[1,2,3]});let bytes=serde_json::to_vec(&future).unwrap();
        let mut db=crate::state::open_store(&path).unwrap();db.transaction(|tx|texo_storage::put_preserving_order(tx,"sessions",s.id.as_str(),&bytes)).unwrap();drop(db);drop(b);
        let restarted=Broker::new(Workspace::load(&path).unwrap(),path.clone());assert_eq!(restarted.session_count(),0);
        let result=apply(&restarted,intent(&restarted,&s),Operation::Close{confirmed_active:true}).await;assert_eq!(result.receipt.unwrap().reason.as_deref(),Some("target_missing"));
        let db=crate::state::open_store(&path).unwrap();assert_eq!(texo_storage::get(db.connection(),"sessions",s.id.as_str()).unwrap().unwrap(),bytes);
    }

}
