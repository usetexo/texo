//! Durable restart operation identity. No second session registry is maintained.
use super::*;
use texo_proto::creation::{Intent, Receipt};

impl Broker {
    fn restart_receipt(&self, id: &str) -> Result<Option<Receipt>> {
        texo_storage::get(self.receipt_store()?.connection(), "restarts", id)?
            .map(|bytes| serde_json::from_slice(&bytes).map_err(Into::into)).transpose()
    }

    fn save_restart_receipt(&self, receipt: &Receipt) -> Result<()> {
        self.receipt_store()?.transaction(|tx| {
            texo_storage::put(tx, "restarts", &receipt.intent.request_id, &serde_json::to_vec(receipt)?, 0)
        })
    }

    pub(super) fn get_restart(&self, id: &str, resource: &str) -> Result<Response> {
        anyhow::ensure!(self.creation_scope()? == resource, "restart resource changed");
        let mut receipt = self.restart_receipt(id)?;
        let session = receipt.as_ref().and_then(|r| self.lock().sessions().iter().find(|s| s.id == r.session).cloned());
        // A final receipt write may fail AFTER the new host was recorded. Its changed PID proves
        // spawn already returned: only persistence remains, no later executable side effect.
        // Project that evidence without overwriting the original accepted receipt.
        if let (Some(receipt), Some(session)) = (&mut receipt, &session)
            && receipt.status == "accepted"
            && matches!(session.liveness, Liveness::Hosted { .. })
            && let Some(prior) = receipt.specification.get("prior_host")
            && *prior != serde_json::to_value(&session.liveness)?
        {
            receipt.status = "ready".into();
        }
        Ok(Response::Restart { receipt: receipt.map(Box::new), session: session.map(Box::new) })
    }

    pub(super) async fn restart_once(&self, session: SessionId, cols: Option<u16>, rows: Option<u16>, restart: Intent) -> Result<Response> {
        anyhow::ensure!(restart.valid() && restart.workspace.is_none() && restart.folder.is_none(), "invalid restart intent");
        anyhow::ensure!(restart.resource.as_deref() == Some(self.creation_scope()?.as_str()), "restart resource changed");
        // Legacy restarts share the gate: two clients cannot both pass the dead-host check.
        let _guard = self.restarting.lock().await;
        let request = serde_json::json!({"session":session,"cols":cols,"rows":rows});
        if let Some(receipt) = self.restart_receipt(&restart.request_id)? {
            anyhow::ensure!(receipt.intent == restart && ["session", "cols", "rows"].iter().all(|key| receipt.specification.get(key) == request.get(key)), "restart request ID content conflict");
            return self.get_restart(&restart.request_id, restart.resource.as_deref().unwrap());
        }
        let prior = self.lock().sessions().iter().find(|s| s.id == session).map(|s| s.liveness.clone());
        let mut specification = request;
        specification["prior_host"] = serde_json::to_value(prior)?;
        let mut receipt = Receipt { intent:restart, session:session.clone(), status:"accepted".into(), error:None, specification };
        self.save_restart_receipt(&receipt)?;
        let result = match self.restart_session(session, cols, rows).await {
            Err(error) if error.is::<host_memory::Denied>() => {
                Ok(Response::Error { message: error.to_string() })
            }
            result => result,
        };
        // An ordinary error can follow spawn/save. Leave accepted query-only on any Err.
        // Only the explicit pre-effect Error response proves rejection.
        if let Ok(reply) = &result {
            match reply {
                Response::Session { .. } => receipt.status = "ready".into(),
                Response::Error { message } => { receipt.status = "failed".into(); receipt.error = Some(message.clone()); }
                _ => anyhow::bail!("unexpected restart response"),
            }
            self.save_restart_receipt(&receipt)?;
        }
        result?;
        self.get_restart(&receipt.intent.request_id, receipt.intent.resource.as_deref().unwrap())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn operation(broker: &Broker) -> Intent {
        let mut intent = Intent::new(None, None);
        intent.resource = Some(broker.creation_scope().unwrap());
        intent
    }

    #[tokio::test]
    async fn queued_restart_can_be_absent_then_finish_without_replaying() {
        let dir = tempfile::tempdir().unwrap();
        let broker = std::sync::Arc::new(Broker::new(Workspace::default(), dir.path().join("state.json")));
        let intent = operation(&broker);
        let session = SessionId::generate();
        let guard = broker.restarting.lock().await;
        let running = broker.clone(); let frozen = intent.clone(); let target = session.clone();
        let pending = tokio::spawn(async move { running.restart_once(target, Some(137), Some(41), frozen).await });
        tokio::task::yield_now().await;
        let Response::Restart { receipt, .. } = broker.get_restart(&intent.request_id, intent.resource.as_deref().unwrap()).unwrap() else { panic!() };
        assert!(receipt.is_none()); // null cannot authorize another operation.
        drop(guard);
        let Response::Restart { receipt, .. } = pending.await.unwrap().unwrap() else { panic!() };
        assert_eq!(receipt.unwrap().status, "failed"); // missing session, explicit pre-effect rejection.
        let reply = broker.restart_once(session.clone(), Some(137), Some(41), intent.clone()).await.unwrap();
        assert!(matches!(reply, Response::Restart { .. }));
        assert!(broker.restart_once(session, Some(80), Some(24), intent).await.is_err());
        assert_eq!(broker.session_count(), 0);
    }

    #[tokio::test]
    async fn accepted_restart_survives_broker_restart_and_is_never_reexecuted() {
        let dir = tempfile::tempdir().unwrap(); let path = dir.path().join("state.json");
        let first = Broker::new(Workspace::default(), path.clone()); let intent = operation(&first);
        let session = SessionId::generate();
        first.save_restart_receipt(&Receipt { intent:intent.clone(), session:session.clone(), status:"accepted".into(), error:None,
            specification:serde_json::json!({"session":session,"cols":null,"rows":null}) }).unwrap();
        let restarted = Broker::new(Workspace::default(), path);
        let Response::Restart { receipt, .. } = restarted.restart_once(session, None, None, intent).await.unwrap() else { panic!() };
        assert_eq!(receipt.unwrap().status, "accepted"); // would be failed if missing-session restart had run.
        assert_eq!(restarted.session_count(), 0);
    }

    #[tokio::test]
    async fn final_receipt_failure_can_be_reconciled_by_the_new_recorded_host() {
        let dir = tempfile::tempdir().unwrap();
        let broker = Broker::new(Workspace::default(), dir.path().join("state.json"));
        let Response::Session { session } = broker.try_handle(Request::CreateSession {
            kind:SessionKind::Page{page:"test".into()},title:None,parent:None,
        }).await.unwrap() else { panic!() };
        let intent = operation(&broker);
        let receipt = Receipt { intent:intent.clone(), session:session.id.clone(), status:"accepted".into(),error:None,
            specification:serde_json::json!({"session":session.id,"cols":null,"rows":null,"prior_host":session.liveness}) };
        broker.save_restart_receipt(&receipt).unwrap();
        let get = || broker.get_restart(&intent.request_id, intent.resource.as_deref().unwrap()).unwrap();
        assert!(matches!(get(),Response::Restart{receipt:Some(r),..} if r.status=="accepted"));
        assert!(matches!(broker.lock().update_session(&session.id, |s| s.liveness=Liveness::Hosted{socket:dir.path().join("host.sock"),pid:123,admission:None}), crate::state::Update::Changed(_)));
        assert!(matches!(get(),Response::Restart{receipt:Some(r),..} if r.status=="ready"));
        assert_eq!(broker.restart_receipt(&intent.request_id).unwrap().unwrap().status,"accepted");
        // Existing operation is read back, never executed again even with a dead socket.
        assert!(matches!(broker.restart_once(session.id,None,None,intent).await.unwrap(),Response::Restart{receipt:Some(r),..} if r.status=="ready"));
    }

    #[tokio::test]
    async fn replacement_resource_and_unreadable_receipts_do_not_run_restart() {
        let dir = tempfile::tempdir().unwrap(); let broker = Broker::new(Workspace::default(), dir.path().join("state.json"));
        let mut intent = operation(&broker); let original = intent.resource.clone().unwrap();
        intent.resource = Some("replacement".into());
        assert!(broker.restart_once(SessionId::generate(), None, None, intent.clone()).await.is_err());
        assert!(broker.get_restart(&intent.request_id, "replacement").is_err());
        intent.resource = Some(original);
        broker.receipt_store().unwrap().transaction(|tx| texo_storage::put(tx, "restarts", &intent.request_id, b"{broken", 0)).unwrap();
        assert!(broker.restart_once(SessionId::generate(), None, None, intent).await.is_err());
        assert_eq!(broker.session_count(), 0);
    }
}
