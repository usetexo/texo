use super::*;
use texo_proto::runtime_draft_proof::{Reply, Request as ProofRequest};

impl Broker {
    pub(in crate::server) async fn read_runtime_draft_proof(
        &self,
        request: ProofRequest,
    ) -> Result<Response> {
        let ProofRequest { origin, query } = request;
        anyhow::ensure!(query.valid(), "invalid original input proof query");
        let session = self.validate_runtime_origin(&origin)?;
        anyhow::ensure!(
            matches!(session.kind, SessionKind::AgentStream { .. }),
            "original input proof requires an agent stream"
        );
        let path = self
            .state_path
            .parent()
            .context("missing original root")?
            .join("agents")
            .join(session.id.as_str())
            .join("events.jsonl");
        let cache = self.agent_history.clone();
        let result =
            tokio::task::spawn_blocking(move || cache.draft_proof(&path, &query)).await??;
        // The complete read is discarded after any owner/root/row replacement,
        // even if its original request ID and scalar proof happened to match.
        self.validate_runtime_origin(&origin)?;
        let (baseline, proof) =
            result.map_or((None, None), |(baseline, proof)| (Some(baseline), proof));
        Ok(Response::RuntimeDraftProof(Reply {
            origin,
            baseline,
            proof,
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use texo_proto::runtime_draft_proof::Query;
    use std::{future::Future, path::Path, task::Poll};

    fn fixture(root: &Path) -> (Broker, texo_proto::runtime::Origin) {
        std::fs::create_dir_all(root).unwrap();
        let mut workspace = Workspace::default();
        let mut session = crate::agent_files::tests::native("abc123", root);
        session.created_at = 42;
        workspace.insert_session(session);
        let broker = Broker::new(workspace, root.join("state.json"));
        let Response::RuntimeCatalog { source, .. } = broker.runtime_catalog(true).unwrap() else {
            panic!("actual source")
        };
        let origin = texo_proto::runtime::Origin {
            protocol: 1,
            machine: "local".into(),
            source,
            session: "abc123".into(),
            created: 42,
            kind: "agent_stream".into(),
        };
        (broker, origin)
    }
    fn request(origin: texo_proto::runtime::Origin) -> Request {
        Request::ReadRuntimeDraftProof(ProofRequest {
            origin,
            query: Query::Baseline {},
        })
    }

    #[tokio::test]
    async fn missing_is_null_without_initializing_history_or_receipts() {
        let temp = tempfile::tempdir().unwrap();
        let (broker, origin) = fixture(temp.path());
        let Response::RuntimeDraftProof(reply) =
            broker.try_handle(request(origin.clone())).await.unwrap()
        else {
            panic!("typed reply")
        };
        assert_eq!(reply.origin, origin);
        assert!(reply.baseline.is_none() && reply.proof.is_none());
        assert!(!temp.path().join("agents").exists());
        assert!(!temp.path().join("agent-requests.sqlite3").exists());
    }

    #[tokio::test]
    async fn foreign_source_birth_kind_and_archived_rows_reject_before_journal_read() {
        let temp = tempfile::tempdir().unwrap();
        let (broker, origin) = fixture(temp.path());
        let path = temp.path().join("agents/abc123/events.jsonl");
        crate::agent_files::tests::append(
            &path,
            &[serde_json::json!({"seq":1,"type":"session_started"})],
        );
        let mut changed = origin.clone();
        changed.source.incarnation = "foreign".into();
        assert!(broker.try_handle(request(changed)).await.is_err());
        let mut changed = origin.clone();
        changed.created += 1;
        assert!(broker.try_handle(request(changed)).await.is_err());
        let mut changed = origin.clone();
        changed.kind = "terminal".into();
        assert!(broker.try_handle(request(changed)).await.is_err());
        assert!(!path.with_extension("panel-epoch.json").exists());
        assert!(matches!(
            broker
                .lock()
                .update_session(&SessionId::from_raw("abc123"), |s| s.archived = true),
            crate::state::Update::Changed(_)
        ));
        assert!(broker.try_handle(request(origin)).await.is_err());
        assert!(!path.with_extension("panel-epoch.json").exists());
    }

    #[test]
    fn source_change_during_pending_io_discards_the_original_observation() {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .max_blocking_threads(1)
            .build()
            .unwrap();
        let temp = tempfile::tempdir().unwrap();
        let (broker, origin) = fixture(temp.path());
        crate::agent_files::tests::append(
            &temp.path().join("agents/abc123/events.jsonl"),
            &[serde_json::json!({"seq":1,"type":"session_started"})],
        );
        runtime.block_on(async {
            let (started_tx, started_rx) = std::sync::mpsc::channel();
            let (release_tx, release_rx) = std::sync::mpsc::channel();
            let blocker = tokio::task::spawn_blocking(move || {
                started_tx.send(()).unwrap();
                release_rx.recv().unwrap();
            });
            started_rx.recv().unwrap();
            let mut reading = std::pin::pin!(broker.try_handle(request(origin)));
            // Poll through the first source check into the queued disk read.
            std::future::poll_fn(|cx| {
                assert!(reading.as_mut().poll(cx).is_pending());
                Poll::Ready(())
            })
            .await;
            std::fs::write(temp.path().join("run/runtime-owner"), "replacement-owner").unwrap();
            release_tx.send(()).unwrap();
            assert!(reading.await.is_err());
            blocker.await.unwrap();
        });
    }
}
