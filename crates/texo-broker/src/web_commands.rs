//! Durable metadata-only operation fence around the original owning Workspace.
use super::*;
use texo_proto::web_browser::{Intent, Mutation, Receipt};
use sha2::{Digest, Sha256};
impl Broker {
    fn web_receipts(&self) -> Result<Vec<Receipt>> {
        texo_storage::rows(self.receipt_store()?.connection(), "browser-operations")?
            .into_iter()
            .map(|(id, bytes)| {
                let r: Receipt = serde_json::from_slice(&bytes)?;
                anyhow::ensure!(
                    id == r.intent.request_id
                        && r.intent.valid()
                        && ["unknown", "saved", "rejected"].contains(&r.outcome.as_str()),
                    "invalid browser operation ledger"
                );
                Ok(r)
            })
            .collect()
    }
    fn save_web_receipt(&self, r: &Receipt) -> Result<()> {
        self.receipt_store()?.transaction(|tx| {
            texo_storage::put(
                tx,
                "browser-operations",
                &r.intent.request_id,
                &serde_json::to_vec(r)?,
                0,
            )
        })
    }
    pub(super) async fn web_command(
        &self,
        intent: Intent,
        mutation: Option<Mutation>,
    ) -> Result<Response> {
        anyhow::ensure!(intent.valid(), "invalid original browser operation");
        if let Some(body) = &mutation {
            let bytes = serde_json::to_vec(body)?;
            anyhow::ensure!(bytes.len() <= 65536, "browser metadata too large");
            let hash = format!("{:x}", Sha256::digest(&bytes));
            anyhow::ensure!(hash == intent.fingerprint, "original browser body mismatch");
        }
        let _guard = self.browser_commands.lock().await;
        let rows = self.web_receipts()?;
        if let Some(old) = rows
            .iter()
            .find(|r| r.intent.request_id == intent.request_id)
        {
            anyhow::ensure!(old.intent == intent, "original browser request conflict");
            return Ok(Response::WebSessionReceipt {
                receipt: old.clone(),
            });
        }
        let mut receipt = Receipt {
            intent: intent.clone(),
            outcome: "rejected".into(),
            revision: None,
            binding_generation: None,
        };
        // Query atomically seals an authenticated original ID that never reached
        // admission. It cannot execute business data or replay an existing unknown.
        if mutation.is_none()
            || intent.resource != self.creation_scope()?
            || rows.iter().any(|r| {
                r.outcome == "unknown"
                    && r.intent.resource == intent.resource
                    && r.intent.session == intent.session
            })
        {
            self.save_web_receipt(&receipt)?;
            return Ok(Response::WebSessionReceipt { receipt });
        }
        receipt.outcome = "unknown".into();
        self.save_web_receipt(&receipt)?;
        let mut valid = false;
        let updated = self.lock().update_session(&intent.session, |s| {
            let SessionKind::Web {
                binding_generation,
                metadata_revision,
                ..
            } = &s.kind
            else {
                return;
            };
            // Definition deletion may clear an archived row's explicit profile
            // without restoring/starting it. No other archived metadata write
            // is admitted; birth/source/generation/revision CAS stays exact.
            if (s.archived && !matches!(mutation.as_ref(), Some(Mutation::Profile {profile: None})))
                || s.created_at != intent.created
                || *binding_generation != intent.binding_generation
                || *metadata_revision != intent.revision
            {
                return;
            }
            valid = true;
            match mutation.as_ref().unwrap() {
                Mutation::Url { url } => {
                    let next = texo_proto::normalize_url(url);
                    if let SessionKind::Web { url, .. } = &mut s.kind {
                        *url = next.clone()
                    };
                    if !s.renamed {
                        s.title = next;
                    }
                }
                Mutation::Title { title } => {
                    s.content_title = Self::clean_opt(Some(texo_proto::model::sanitize_title(title)))
                }
                Mutation::Profile { profile } => {
                    if let SessionKind::Web {
                        profile: current, ..
                    } = &mut s.kind
                    {
                        *current = Self::clean_opt(profile.clone())
                    }
                }
            }
            // A successful explicit no-op is still a later admitted intent.
            if let SessionKind::Web {
                metadata_revision, ..
            } = &mut s.kind
            {
                *metadata_revision = intent.revision + 1;
            }
        });
        if !valid {
            receipt.outcome = "rejected".into();
            self.save_web_receipt(&receipt)?;
            return Ok(Response::WebSessionReceipt { receipt });
        }
        let (revision, binding_generation) = match &updated {
            Update::Changed(s) => match s.kind {
                SessionKind::Web {
                    metadata_revision,
                    binding_generation,
                    ..
                } => (metadata_revision, binding_generation),
                _ => unreachable!(),
            },
            _ => anyhow::bail!("browser mutation was not recorded"),
        };
        // Failure may follow the model change. Preserve unknown, never infer a
        // successful original operation from any current URL/profile/revision.
        self.changed(intent.session, updated).await?;
        receipt.outcome = "saved".into();
        receipt.revision = Some(revision);
        receipt.binding_generation = Some(binding_generation);
        self.save_web_receipt(&receipt)?;
        Ok(Response::WebSessionReceipt { receipt })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    async fn fixture() -> (tempfile::TempDir, Broker, Session) {
        let dir = tempfile::tempdir().unwrap();
        let broker = Broker::new(Workspace::default(), dir.path().join("state.json"));
        let kind = serde_json::from_value(
            serde_json::json!({"kind":"web","url":"https://example.invalid/start"}),
        )
        .unwrap();
        let Response::Session { session } = broker
            .try_handle(Request::CreateSession {
                kind,
                title: None,
                parent: None,
            })
            .await
            .unwrap()
        else {
            panic!()
        };
        (dir, broker, *session)
    }
    fn frozen(b: &Broker, s: &Session, body: &Mutation) -> Intent {
        let SessionKind::Web {
            binding_generation,
            metadata_revision,
            ..
        } = s.kind
        else {
            panic!()
        };
        Intent {
            request_id: texo_proto::creation::Intent::new(None, None).request_id,
            resource: b.creation_scope().unwrap(),
            session: s.id.clone(),
            created: s.created_at,
            binding_generation,
            revision: metadata_revision,
            fingerprint: format!("{:x}", Sha256::digest(serde_json::to_vec(body).unwrap())),
        }
    }
    fn current(b: &Broker) -> Session {
        b.lock().sessions()[0].clone()
    }
    fn receipt(r: Response) -> Receipt {
        let Response::WebSessionReceipt { receipt } = r else {
            panic!()
        };
        receipt
    }
    async fn archive_profile(b: &Broker, s: &Session) -> Session {
        b.try_handle(Request::SetSessionWebProfile {
            session: s.id.clone(), profile: Some("737c5064-bba2-47ee-a205-af55eb634d24".into()),
        }).await.unwrap();
        b.try_handle(Request::SetSessionArchived {session:s.id.clone(),archived:true}).await.unwrap();
        current(b)
    }
    #[tokio::test]
    async fn archived_profile_clear_preserves_archive_url_birth_pid_and_original_receipt_on_reopen() {
        let (_dir,b,s)=fixture().await;
        let before=archive_profile(&b,&s).await;
        let Response::WebSessions {profile_reference_clear_archived,..}=b.try_handle(Request::WebSessions).await.unwrap() else {panic!()};
        assert!(profile_reference_clear_archived);
        let body=Mutation::Profile {profile:None};
        let intent=frozen(&b,&before,&body);
        let saved=receipt(b.web_command(intent.clone(),Some(body.clone())).await.unwrap());
        assert_eq!(saved.outcome,"saved");
        let after=current(&b);
        assert!(after.archived);
        assert_eq!(after.created_at,before.created_at);
        assert_eq!(after.liveness,before.liveness);
        assert_eq!(after.title,before.title);
        assert_eq!(after.content_title,before.content_title);
        let SessionKind::Web {url:old_url,binding_generation:old_binding,metadata_revision:old_revision,..}=before.kind else {panic!()};
        let SessionKind::Web {url,profile,binding_generation,metadata_revision,..}=&after.kind else {panic!()};
        assert_eq!(*url,old_url);assert_eq!(*profile,None);
        assert_eq!(*binding_generation,old_binding+1);assert_eq!(*metadata_revision,old_revision+1);
        assert_eq!(receipt(b.web_command(intent.clone(),Some(body)).await.unwrap()),saved);
        let reopened=Broker::new(Workspace::load(&b.state_path).unwrap(),b.state_path.clone());
        assert_eq!(receipt(reopened.web_command(intent,None).await.unwrap()),saved);
        assert!(current(&reopened).archived);
    }
    #[tokio::test]
    async fn archived_rows_still_reject_navigation_title_and_every_non_null_profile_write() {
        let (_dir,b,s)=fixture().await;
        let before=archive_profile(&b,&s).await;
        for body in [Mutation::Url {url:"https://private.invalid/changed".into()},Mutation::Title {title:"changed".into()},Mutation::Profile {profile:Some("other-profile".into())},Mutation::Profile {profile:Some("".into())}] {
            let intent=frozen(&b,&before,&body);
            assert_eq!(receipt(b.web_command(intent,Some(body)).await.unwrap()).outcome,"rejected");
            assert_eq!(serde_json::to_value(current(&b)).unwrap(),serde_json::to_value(&before).unwrap());
        }
    }
    #[tokio::test]
    async fn archived_nil_clear_keeps_original_source_birth_revision_and_profile_aba_guards() {
        let (_dir,b,s)=fixture().await;
        let before=archive_profile(&b,&s).await;
        let body=Mutation::Profile {profile:None};
        let old=frozen(&b,&before,&body);
        for profile in ["different-profile","737c5064-bba2-47ee-a205-af55eb634d24"] {
            b.try_handle(Request::SetSessionWebProfile {session:s.id.clone(),profile:Some(profile.into())}).await.unwrap();
        }
        assert_eq!(receipt(b.web_command(old,Some(body.clone())).await.unwrap()).outcome,"rejected");
        for kind in ["resource","birth","revision","binding"] {
            let mut intent=frozen(&b,&current(&b),&body);
            match kind {"resource"=>intent.resource="other-original-source".into(),"birth"=>intent.created+=1,"revision"=>intent.revision+=1,_=>intent.binding_generation+=1}
            assert_eq!(receipt(b.web_command(intent,Some(body.clone())).await.unwrap()).outcome,"rejected");
        }
        assert!(current(&b).archived);
        assert!(matches!(current(&b).kind,SessionKind::Web {profile:Some(_),..}));
        let sealed=frozen(&b,&current(&b),&body);
        let rejected=receipt(b.web_command(sealed.clone(),None).await.unwrap());
        assert_eq!(rejected.outcome,"rejected");assert_eq!(receipt(b.web_command(sealed,Some(body)).await.unwrap()),rejected);
    }
    #[tokio::test]
    async fn original_receipt_survives_direct_native_changes_and_duplicate_body_conflict() {
        let (_dir, b, s) = fixture().await;
        let body = Mutation::Url {
            url: "https://example.invalid/next".into(),
        };
        let intent = frozen(&b, &s, &body);
        let saved = receipt(
            b.web_command(intent.clone(), Some(body.clone()))
                .await
                .unwrap(),
        );
        assert_eq!(saved.outcome, "saved");
        b.try_handle(Request::SetSessionUrl {
            session: s.id.clone(),
            url: "https://example.invalid/native".into(),
        })
        .await
        .unwrap();
        assert_eq!(
            receipt(b.web_command(intent.clone(), Some(body)).await.unwrap()),
            saved
        );
        assert!(
            b.web_command(
                intent.clone(),
                Some(Mutation::Url {
                    url: "https://other.invalid".into()
                })
            )
            .await
            .is_err()
        );
        assert_eq!(receipt(b.web_command(intent, None).await.unwrap()), saved);
        let loaded = Workspace::load(&b.state_path).unwrap();
        assert!(
            matches!(&loaded.sessions()[0].kind,SessionKind::Web{url,..} if url.ends_with("/native"))
        );
    }
    #[tokio::test]
    async fn query_seals_unadmitted_a_before_b_and_cas_rejects_native_url_aba() {
        let (_dir, b, s) = fixture().await;
        let a = Mutation::Url {
            url: "https://example.invalid/late-a".into(),
        };
        let ia = frozen(&b, &s, &a);
        assert_eq!(
            receipt(b.web_command(ia.clone(), None).await.unwrap()).outcome,
            "rejected"
        );
        let body = Mutation::Url {
            url: "https://example.invalid/B".into(),
        };
        let ib = frozen(&b, &s, &body);
        assert_eq!(
            receipt(b.web_command(ib, Some(body)).await.unwrap()).outcome,
            "saved"
        );
        assert_eq!(
            receipt(b.web_command(ia, Some(a)).await.unwrap()).outcome,
            "rejected"
        );
        let s = current(&b);
        let body = Mutation::Title {
            title: "stale title".into(),
        };
        let i = frozen(&b, &s, &body);
        for url in ["https://example.invalid/C", "https://example.invalid/B"] {
            b.try_handle(Request::SetSessionUrl {
                session: s.id.clone(),
                url: url.into(),
            })
            .await
            .unwrap();
        }
        assert_eq!(
            receipt(b.web_command(i, Some(body)).await.unwrap()).outcome,
            "rejected"
        );
    }
    #[tokio::test]
    async fn successful_noop_admission_advances_revision_and_original_source_is_exact() {
        let (_dir, b, s) = fixture().await;
        let body = Mutation::Url {
            url: "https://example.invalid/start".into(),
        };
        let intent = frozen(&b, &s, &body);
        let r = receipt(
            b.web_command(intent.clone(), Some(body.clone()))
                .await
                .unwrap(),
        );
        assert_eq!(r.revision, Some(1));
        let mut wrong = frozen(&b, &current(&b), &body);
        wrong.created += 1;
        assert_eq!(
            receipt(b.web_command(wrong, Some(body.clone())).await.unwrap()).outcome,
            "rejected"
        );
        let mut wrong = frozen(&b, &current(&b), &body);
        wrong.binding_generation += 1;
        assert_eq!(
            receipt(b.web_command(wrong, Some(body.clone())).await.unwrap()).outcome,
            "rejected"
        );
        let mut wrong = frozen(&b, &current(&b), &body);
        wrong.resource = "other-account-source".into();
        assert_eq!(
            receipt(b.web_command(wrong, Some(body)).await.unwrap()).outcome,
            "rejected"
        );
    }
    #[tokio::test]
    async fn actual_session_storage_failure_is_unknown_on_reopen_and_never_replayed() {
        let (_dir, b, s) = fixture().await;
        let body = Mutation::Url {
            url: "https://example.invalid/not-confirmed".into(),
        };
        let intent = frozen(&b, &s, &body);
        let database = texo_storage::database_path(&b.state_path);
        let backup = database.with_extension("backup");
        std::fs::rename(&database, &backup).unwrap();
        std::fs::create_dir(&database).unwrap();
        assert!(
            b.web_command(intent.clone(), Some(body.clone()))
                .await
                .is_err()
        );
        assert_eq!(
            receipt(b.web_command(intent.clone(), None).await.unwrap()).outcome,
            "unknown"
        );
        std::fs::remove_dir(&database).unwrap();
        std::fs::rename(&backup, &database).unwrap();
        let reopened = Broker::new(
            Workspace::load(&b.state_path).unwrap(),
            b.state_path.clone(),
        );
        assert_eq!(
            receipt(
                reopened
                    .web_command(intent.clone(), Some(body))
                    .await
                    .unwrap()
            )
            .outcome,
            "unknown"
        );
        let later = Mutation::Title {
            title: "blocked".into(),
        };
        let next = frozen(&reopened, &current(&reopened), &later);
        assert_eq!(
            receipt(reopened.web_command(next, Some(later)).await.unwrap()).outcome,
            "rejected"
        );
        assert!(
            matches!(&current(&reopened).kind,SessionKind::Web{url,..} if url.ends_with("/start"))
        );
    }
    #[tokio::test]
    async fn corrupt_metadata_row_stops_writes_and_preserves_original_bytes() {
        let (_dir, b, s) = fixture().await;
        let body = Mutation::Title {
            title: "private".into(),
        };
        let intent = frozen(&b, &s, &body);
        b.receipt_store()
            .unwrap()
            .transaction(|tx| texo_storage::put(tx, "browser-operations", "broken", b"{", 0))
            .unwrap();
        assert!(b.web_command(intent, Some(body)).await.is_err());
        assert_eq!(
            texo_storage::get(
                b.receipt_store().unwrap().connection(),
                "browser-operations",
                "broken"
            )
            .unwrap()
            .unwrap(),
            b"{"
        );
    }
}
