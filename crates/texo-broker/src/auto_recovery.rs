//! Recover lost conversation hosts centrally, including while no UI is open.
//! The existing restart gate and host socket are the sole execution authority.
use super::*;

fn eligible(session: &Session, run: &std::path::Path) -> bool {
    !session.archived
        && matches!(session.liveness, Liveness::Restorable)
        && matches!(session.state, SessionState::Exited { code: -1 })
        && matches!(&session.kind, SessionKind::AgentStream { command, .. }
            if texo_proto::agent_session::recoverable_command(command))
        // A present or unreadable disposition is not evidence of a crash.
        && matches!(std::fs::symlink_metadata(texo_proto::paths::session_exit_in(run, &session.id)),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound)
}

impl Broker {
    pub(super) async fn recover_dead_agent_hosts(&self) {
        let Some(root) = self.state_path.parent() else { return; };
        let run = root.join("run");
        let ids: Vec<_> = self.lock().sessions().iter()
            .filter(|session| eligible(session, &run)).map(|session| session.id.clone()).collect();
        // One sweep, one attempt per session. Failed launches retry at the next
        // sweep; no client, popup or manual reconnect is required.
        for id in ids {
            let _guard = self.restarting.lock().await;
            let allowed = self.lock().sessions().iter()
                .find(|session| session.id == id).is_some_and(|session| eligible(session, &run));
            if !allowed { continue; }
            if let Err(error) = self.restart_session(id.clone(), None, None).await {
                if error.is::<host_memory::Denied>() {
                    // The monitor will reopen starts for all candidates together.
                    break;
                }
                tracing::warn!(session = %id, "Automatic host recovery is incomplete; retrying: {error:#}");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn memory_refusal_defers_recovery_and_preserves_the_original_session() {
        let dir = tempfile::tempdir().unwrap();
        let mut session = crate::agent_files::tests::native("test", dir.path());
        session.kind = SessionKind::AgentStream {
            command: vec!["texo-agent".into(), "--stdio".into()], cwd: dir.path().into(),
            env: vec![], login: false,
        };
        session.liveness = Liveness::Restorable;
        session.state = SessionState::Exited { code: -1 };
        let mut workspace = Workspace::default();
        workspace.insert_session(session.clone());
        let broker = Broker::new(workspace, dir.path().join("state.json"));
        let mut events = broker.events.subscribe();
        broker.host_memory.update(tokio::time::Instant::now(), Err(host_memory::Denied::Unknown), &broker.events);
        broker.recover_dead_agent_hosts().await;
        broker.recover_dead_agent_hosts().await;

        let mut restart = texo_proto::creation::Intent::new(None, None);
        restart.resource = Some(broker.creation_scope().unwrap());
        let restarted = broker.try_handle(Request::RestartSessionOnce {
            session: session.id.clone(), cols: None, rows: None, restart,
        }).await.unwrap();
        let Response::Restart { receipt: Some(receipt), .. } = restarted else { panic!("missing restart refusal receipt") };
        assert_eq!(receipt.status, "failed");
        assert!(receipt.error.unwrap().starts_with("HOST_MEMORY_UNKNOWN:"));
        let existing = broker.lock().sessions()[0].clone();
        assert_eq!(existing.id, session.id);
        assert_eq!(existing.parent, session.parent);
        assert_eq!(existing.state, session.state);
        assert_eq!(existing.liveness, session.liveness);
        assert!(matches!(
            events.try_recv(),
            Ok(Event::HostMemoryChanged {
                blocked: true,
                reason: Some(ref reason),
            }) if reason.starts_with("HOST_MEMORY_UNKNOWN:")
        ));
        assert!(events.try_recv().is_err());
    }
    #[tokio::test]
    async fn late_exit_receipt_cannot_retire_a_replacement_with_the_same_pid() {
        let dir = tempfile::tempdir().unwrap();
        let mut session = crate::agent_files::tests::native("exit-generation", dir.path());
        session.liveness = Liveness::Hosted { socket: dir.path().join("absent.sock"), pid: 12345, admission: Some("current-birth".into()) };
        let id = session.id.clone();
        let mut workspace = Workspace::default();
        workspace.insert_session(session);
        let broker = Broker::new(workspace, dir.path().join("state.json"));
        broker.mark_unreachable_host(&id, Some((12345, "previous-birth"))).await;
        assert!(matches!(broker.lock().sessions()[0].liveness, Liveness::Hosted { .. }));
        broker.mark_unreachable_host(&id, Some((12344, "current-birth"))).await;
        assert!(matches!(broker.lock().sessions()[0].liveness, Liveness::Hosted { .. }));
        broker.mark_unreachable_host(&id, Some((12345, "current-birth"))).await;
        assert_eq!(broker.lock().sessions()[0].liveness, Liveness::Restorable);
    }
    #[test]
    fn only_a_lost_interactive_host_is_recovered() {
        let dir = tempfile::tempdir().unwrap();
        let id = SessionId::generate();
        let mut session = crate::agent_files::tests::native(id.as_str(), dir.path());
        session.kind = SessionKind::AgentStream {
            command: vec!["texo-agent".into(), "--stdio".into()], cwd: dir.path().into(), env: vec![], login: false,
        };
        session.liveness = Liveness::Restorable;
        session.state = SessionState::Exited { code: -1 };
        assert!(eligible(&session, dir.path()));
        session.archived = true;
        assert!(!eligible(&session, dir.path()));
        session.archived = false;
        std::fs::write(texo_proto::paths::session_exit_in(dir.path(), &id), r#"{"code":0}"#).unwrap();
        assert!(!eligible(&session, dir.path()), "normal exit must remain stopped");
        std::fs::remove_file(texo_proto::paths::session_exit_in(dir.path(), &id)).unwrap();
        session.state = SessionState::Exited { code: 0 };
        assert!(!eligible(&session, dir.path()));
        session.state = SessionState::Exited { code: -1 };
        if let SessionKind::AgentStream { command, .. } = &mut session.kind { *command = vec!["sh".into(), "work.sh".into()]; }
        assert!(!eligible(&session, dir.path()));
    }
}
