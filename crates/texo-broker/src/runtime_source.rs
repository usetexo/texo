//! Read-only identities bound to the actual broker root, never layout authority.
use super::*;
use sha2::{Digest, Sha256};
use std::os::unix::fs::MetadataExt;
#[path = "runtime_source/draft_proof.rs"]
mod draft_proof;
pub(super) struct Binding {
    path: PathBuf,
    lease: texo_io::root_lease::RootLease,
    device: u64,
    inode: u64,
    resource: String,
    root: String,
    incarnation: String,
    revoked: std::sync::atomic::AtomicBool,
}
impl Binding {
    pub(super) fn capture(broker: &Broker) -> Result<Self> {
        let path = broker
            .state_path
            .parent()
            .context("missing broker root")?
            .to_path_buf();
        std::fs::create_dir_all(&path)?;
        let lease = texo_io::root_lease::RootLease::capture(&path)?;
        let meta = std::fs::metadata(&path)?;
        let resource = broker.creation_scope()?;
        let root = format!(
            "{:x}",
            Sha256::digest(format!("{}:{}:{}", meta.dev(), meta.ino(), resource).as_bytes())
        );
        let incarnation = texo_proto::creation::Intent::new(None, None).request_id;
        let run = path.join("run");
        std::fs::create_dir_all(&run)?;
        use std::io::Write;
        let temp = run.join(format!("runtime-owner.{incarnation}.tmp"));
        let mut out = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temp)?;
        out.write_all(incarnation.as_bytes())?;
        out.sync_all()?;
        std::fs::rename(&temp, run.join("runtime-owner"))?;
        std::fs::File::open(&run)?.sync_all()?;
        let opened = std::fs::metadata(&path)?;
        anyhow::ensure!(
            opened.dev() == meta.dev() && opened.ino() == meta.ino(),
            "broker root changed during capture"
        );
        let value = Self {
            path,
            lease,
            device: meta.dev(),
            inode: meta.ino(),
            resource,
            root,
            incarnation,
            revoked: std::sync::atomic::AtomicBool::new(false),
        };
        value.check(broker)?;
        Ok(value)
    }
    pub(super) fn check(&self, _broker: &Broker) -> Result<()> {
        self.current()
    }
    pub(super) fn current(&self) -> Result<()> {
        use std::sync::atomic::Ordering;
        anyhow::ensure!(
            !self.revoked.load(Ordering::Acquire),
            "broker source retired"
        );
        let result = self.check_current();
        if result.is_err() {
            self.revoked.store(true, Ordering::Release);
        }
        result
    }
    pub(super) fn check_source(&self, source:&texo_proto::broker::RuntimeSource)->Result<()> {
        self.current()?;
        anyhow::ensure!(source.protocol==1&&source.resource==self.resource&&source.root==self.root&&source.incarnation==self.incarnation,"original file preview runtime source changed");
        Ok(())
    }
    fn check_current(&self) -> Result<()> {
        self.lease.check()?;
        let meta = std::fs::metadata(&self.path)?;
        anyhow::ensure!(
            meta.dev() == self.device && meta.ino() == self.inode,
            "broker root replaced"
        );
        anyhow::ensure!(
            std::fs::read_to_string(self.path.join("run/runtime-owner"))? == self.incarnation,
            "broker owner changed"
        );
        // A deleted/replaced resource file is not repaired by this read service.
        let resource = std::fs::read_to_string(self.path.join("creation-resource-id"))?;
        anyhow::ensure!(resource.trim() == self.resource, "broker resource replaced");
        Ok(())
    }
}
impl Broker {
    pub(super) fn host_birth(&self, s: &Session) -> Result<texo_proto::runtime::Birth> {
        let b = self
            .runtime_source
            .as_ref()
            .context("runtime source unconfirmed")?;
        b.check(self)?;
        Ok(texo_proto::runtime::Birth {
            protocol: 1,
            resource: b.resource.clone(),
            root: b.root.clone(),
            session: s.id.to_string(),
            created: s.created_at,
            kind: s.kind.tag().into(),
            host: texo_proto::creation::Intent::new(None, None).request_id,
        })
    }
    pub(super) fn validate_runtime_origin(&self,a:&texo_proto::runtime::Origin)->Result<Session>{
        anyhow::ensure!(a.valid(),"original session metadata invalid");let b=self.runtime_source.as_ref().context("runtime root unconfirmed")?;b.check(self)?;
        anyhow::ensure!(a.source.resource==b.resource&&a.source.root==b.root&&a.source.incarnation==b.incarnation,"original runtime source changed");
        let state=self.lock();let mut found=state.sessions().iter().filter(|s|s.id.as_str()==a.session);let s=found.next().context("original session missing")?;anyhow::ensure!(found.next().is_none()&&!s.archived&&s.created_at==a.created&&s.kind.tag()==a.kind,"original session replaced or ambiguous");let session=s.clone();b.check(self)?;Ok(session)
    }
    pub(super) async fn read_runtime(&self,origin:texo_proto::runtime::Origin,epoch:Option<String>,before:Option<u64>)->Result<Response>{
        let session=self.validate_runtime_origin(&origin)?;
        let page=if matches!(session.kind,SessionKind::AgentStream{..}){
            let path=self.state_path.parent().context("missing original root")?.join("agents").join(session.id.as_str()).join("events.jsonl");
            if path.exists(){let cache=self.agent_history.clone();Some(tokio::task::spawn_blocking(move||cache.read(&path,None,epoch.as_deref(),before)).await??)}else{None}
        }else{None};
        self.validate_runtime_origin(&origin)?;Ok(Response::RuntimeRead{origin,page})
    }
    pub(super) fn validate_attach(&self, a: &texo_proto::runtime::Attach) -> Result<PathBuf> {
        anyhow::ensure!(a.valid(), "runtime attach identity invalid");
        let b = self
            .runtime_source
            .as_ref()
            .context("runtime source unconfirmed")?;
        b.check(self)?;
        anyhow::ensure!(
            a.source.resource == b.resource
                && a.source.root == b.root
                && a.source.incarnation == b.incarnation,
            "runtime source changed"
        );
        let state = self.lock();
        let mut found = state
            .sessions()
            .iter()
            .filter(|s| s.id.as_str() == a.session);
        let s = found.next().context("original session missing")?;
        anyhow::ensure!(found.next().is_none(), "ambiguous original session");
        anyhow::ensure!(
            !s.archived && s.created_at == a.created && s.kind.tag() == a.kind,
            "original session replaced"
        );
        let Liveness::Hosted {
            socket,
            admission: Some(host),
            ..
        } = &s.liveness
        else {
            anyhow::bail!("original host lacks atomic admission; reopen it explicitly")
        };
        anyhow::ensure!(host == &a.host, "original host replaced");
        b.check(self)?;
        Ok(socket.with_extension("a"))
    }
    pub(super) fn runtime_catalog(&self, include_archived: bool) -> Result<Response> {
        let b = self
            .runtime_source
            .as_ref()
            .context("runtime root unconfirmed")?;
        b.check(self)?;
        let state = self.lock();
        let sessions = state
            .sessions()
            .iter()
            .filter(|s| include_archived || !s.archived)
            .cloned()
            .collect();
        b.check(self)?;
        Ok(Response::RuntimeCatalog {
            source: texo_proto::broker::RuntimeSource {
                protocol: 1,
                resource: b.resource.clone(),
                root: b.root.clone(),
                incarnation: b.incarnation.clone(),
            },
            sessions,
        })
    }
    pub(super) fn runtime_sessions(&self) -> Result<Response> {
        let binding = self
            .runtime_source
            .as_ref()
            .context("runtime root unconfirmed")?;
        binding.check(self)?;
        let state = self.lock();
        let sessions = state
            .sessions()
            .iter()
            .map(|s| texo_proto::broker::RuntimeSession {
                session: s.id.to_string(),
                created: s.created_at,
                kind: s.kind.tag().into(),
                archived: s.archived,
                host: match &s.liveness {
                    Liveness::Hosted { admission, .. } => admission.clone(),
                    _ => None,
                },
            })
            .collect();
        binding.check(self)?;
        Ok(Response::RuntimeSessions {
            protocol: 1,
            resource: binding.resource.clone(),
            root: binding.root.clone(),
            incarnation: binding.incarnation.clone(),
            sessions,
        })
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    async fn file_fixture(root: &std::path::Path) -> (Broker, serde_json::Value, texo_proto::broker::RuntimeSource) {
        std::fs::create_dir_all(root).unwrap();
        let document=root.join("private.txt");std::fs::write(&document,b"private bytes").unwrap();
        let broker=Broker::new(Workspace::default(),root.join("state.json"));
        let created=broker.try_handle(serde_json::from_value(serde_json::json!({"req":"create_session","kind":"file","path":document})).unwrap()).await.unwrap();
        let session=serde_json::to_value(created).unwrap()["session"].clone();
        let Response::RuntimeCatalog{source,..}=broker.try_handle(Request::RuntimeCatalog { include_archived: true }).await.unwrap() else {panic!("actual runtime catalog")};
        (broker,session,source)
    }
    fn file_request(source:&texo_proto::broker::RuntimeSource,session:&serde_json::Value,action:&str,path:&std::path::Path)->Request {
        let command=match action {
            "open"=>serde_json::json!({"action":"open","id":"11111111-1111-4111-8111-111111111111","session":session["id"],"expected_created":session["created_at"],"expected_path":path}),
            _=>serde_json::json!({"action":"read","id":"11111111-1111-4111-8111-111111111111","session":session["id"],"path":path,"offset":0,"len":1}),
        };
        serde_json::from_value(serde_json::json!({"req":"file_preview","source":source,"command":command})).unwrap()
    }
    #[tokio::test]
    async fn file_previews_reject_a_foreign_runtime_before_open() {
        let temp=tempfile::tempdir().unwrap();let root=temp.path().join("home");
        let (broker,session,mut source)=file_fixture(&root).await;
        source.incarnation="another-broker-lifetime".into();
        assert!(broker.try_handle(file_request(&source,&session,"open",&root.join("private.txt"))).await.is_err(),"a matching raw session ID/created/path cannot substitute another runtime");
    }
    #[tokio::test]
    async fn file_previews_retire_when_runtime_root_changes() {
        let temp=tempfile::tempdir().unwrap();let root=temp.path().join("home");
        let (broker,session,source)=file_fixture(&root).await;let path=root.join("private.txt");
        broker.try_handle(file_request(&source,&session,"open",&path)).await.unwrap();
        broker.try_handle(file_request(&source,&session,"read",&path)).await.unwrap();
        std::fs::write(root.join("run/runtime-owner"),"replacement broker").unwrap();
        assert!(broker.try_handle(file_request(&source,&session,"read",&path)).await.is_err(),"a replaced owning broker cannot keep delivering the old file lease");
    }
    #[tokio::test]
    async fn source_is_atomic_and_same_path_replacement_fails_closed() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("replica");
        std::fs::create_dir(&root).unwrap();
        let b = Broker::new(Workspace::default(), root.join("state.json"));
        let Response::RuntimeSessions {
            resource,
            root: token,
            ..
        } = b.try_handle(Request::RuntimeSessions).await.unwrap()
        else {
            panic!()
        };
        assert_eq!(resource, b.creation_scope().unwrap());
        assert!(!token.is_empty());
        let Response::RuntimeCatalog { source, sessions } =
            b.try_handle(Request::RuntimeCatalog { include_archived: true }).await.unwrap()
        else {
            panic!("bound catalog")
        };
        assert_eq!(source.resource, resource);
        assert_eq!(source.root, token);
        assert!(sessions.is_empty());
        let restarted = Broker::new(Workspace::default(), root.join("state.json"));
        let Response::RuntimeCatalog { source: next, .. } =
            restarted.try_handle(Request::RuntimeCatalog { include_archived: true }).await.unwrap()
        else {
            panic!("restarted catalog")
        };
        assert_eq!(next.resource, source.resource);
        assert_eq!(next.root, source.root);
        assert_ne!(next.incarnation, source.incarnation);
        assert!(b.try_handle(Request::RuntimeSessions).await.is_err());
        let old = temp.path().join("old");
        std::fs::rename(&root, &old).unwrap();
        std::fs::create_dir(&root).unwrap();
        assert!(b.try_handle(Request::RuntimeSessions).await.is_err());
        let fresh = Broker::new(Workspace::default(), root.join("state.json"));
        let Response::RuntimeSessions { resource: next, .. } =
            fresh.try_handle(Request::RuntimeSessions).await.unwrap()
        else {
            panic!()
        };
        assert_ne!(next, resource);
    }

    #[tokio::test]
    async fn the_catalog_can_leave_archived_sessions_out() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("home");
        std::fs::create_dir_all(&root).unwrap();
        let broker = Broker::new(Workspace::default(), root.join("state.json"));
        let mut ids = Vec::new();
        for name in ["live", "old"] {
            let path = root.join(name);
            std::fs::write(&path, b"x").unwrap();
            let created = broker
                .try_handle(serde_json::from_value(serde_json::json!({"req":"create_session","kind":"file","path":path})).unwrap())
                .await
                .unwrap();
            ids.push(serde_json::to_value(created).unwrap()["session"]["id"].as_str().unwrap().to_string());
        }
        broker
            .try_handle(serde_json::from_value(serde_json::json!({"req":"set_session_archived","session":ids[1],"archived":true})).unwrap())
            .await
            .unwrap();
        let listed = |res: Response| match res {
            Response::RuntimeCatalog { sessions, .. } => sessions.into_iter().map(|s| s.id.to_string()).collect::<Vec<_>>(),
            other => panic!("要的是目录，拿到 {other:?}"),
        };
        let legacy: Request = serde_json::from_str(r#"{"req":"runtime_catalog"}"#).unwrap();
        let all = listed(broker.try_handle(legacy).await.unwrap());
        assert_eq!(all.len(), 2, "{all:?}");
        let filtered: Request = serde_json::from_str(r#"{"req":"runtime_catalog","include_archived":false}"#).unwrap();
        assert_eq!(listed(broker.try_handle(filtered).await.unwrap()), vec![ids[0].clone()]);
    }
}
