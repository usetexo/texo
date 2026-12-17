use super::*;
use tokio::io::AsyncReadExt;
impl Broker {
    pub(super) async fn handshake_attach(
        &self,
        upstream: &mut UnixStream,
        a: &texo_proto::runtime::Attach,
    ) -> Result<()> {
        self.validate_attach(a)?;
        let expected = {
            let state = self.lock();
            state
                .sessions()
                .iter()
                .find(|s| s.id.as_str() == a.session)
                .and_then(|s| match &s.liveness {
                    Liveness::Hosted { pid, .. } => Some(*pid),
                    _ => None,
                })
                .context("host PID missing")?
        };
        anyhow::ensure!(
            upstream.peer_cred()?.pid() == Some(expected as i32),
            "original host PID changed"
        );
        let mut request = serde_json::to_vec(a)?;
        request.push(b'\n');
        upstream.write_all(&request).await?;
        let reply = tokio::time::timeout(std::time::Duration::from_secs(5), async {
            let mut value = Vec::new();
            loop {
                let mut b = [0];
                anyhow::ensure!(
                    upstream.read(&mut b).await? == 1,
                    "original host admission disconnected"
                );
                if b[0] == b'\n' {
                    break;
                }
                value.push(b[0]);
                anyhow::ensure!(value.len() <= 16384, "host proof too large");
            }
            anyhow::Ok(value)
        })
        .await??;
        let birth: texo_proto::runtime::Birth = serde_json::from_slice(&reply)?;
        anyhow::ensure!(birth == a.birth(), "host birth proof mismatch");
        self.validate_attach(a)?;
        Ok(())
    }
    pub(super) async fn splice_attached(
        &self,
        mut client: tokio::net::unix::OwnedReadHalf,
        mut out: tokio::net::unix::OwnedWriteHalf,
        upstream: UnixStream,
        pending: Vec<u8>,
        a: texo_proto::runtime::Attach,
    ) -> Result<()> {
        let (mut read, mut write) = upstream.into_split();
        let input = async {
            if !pending.is_empty() {
                self.validate_attach(&a)?;
                write.write_all(&pending).await?;
            }
            let mut bytes = vec![0; 16384];
            loop {
                let n = client.read(&mut bytes).await?;
                if n == 0 {
                    return anyhow::Ok(());
                }
                self.validate_attach(&a)?;
                write.write_all(&bytes[..n]).await?;
            }
        };
        tokio::select! {r=input=>r,r=tokio::io::copy(&mut read,&mut out)=>{r?;Ok(())}}
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    #[tokio::test]
    #[ignore = "requires explicit private compiled texo-session in PATH; runs only its own offline host"]
    async fn actual_owner_and_host_reject_created_kind_aba_and_old_inputs() {
        let root = PathBuf::from("/tmp").join(format!(
            "texo-own-admit-{}",
            texo_proto::creation::Intent::new(None, None).request_id
        ));
        std::fs::create_dir_all(&root).unwrap();
        let previous = std::env::var_os("TEXO_HOME");
        unsafe {
            std::env::set_var("TEXO_HOME", &root);
        }
        struct Cleanup {
            root: PathBuf,
            previous: Option<std::ffi::OsString>,
            pid: Option<u32>,
        }
        impl Drop for Cleanup {
            fn drop(&mut self) {
                if let Some(pid) = self.pid {
                    if let Some(pid) = rustix::process::Pid::from_raw(pid as i32) {
                        let _ = rustix::process::kill_process(pid, rustix::process::Signal::TERM);
                    }
                }
                unsafe {
                    if let Some(value) = &self.previous {
                        std::env::set_var("TEXO_HOME", value)
                    } else {
                        std::env::remove_var("TEXO_HOME")
                    }
                }
                let _ = std::fs::remove_dir_all(&self.root);
            }
        }
        let mut cleanup = Cleanup {
            root: root.clone(),
            previous,
            pid: None,
        };
        let broker = Arc::new(Broker::new(Workspace::default(), root.join("state.json")));
        let kind = SessionKind::Terminal {
            command: vec![
                "/bin/sh".into(),
                "-c".into(),
                "while IFS= read -r line; do printf 'actual-owner:%s\\n' \"$line\"; printf '%s\\n' \"$line\" >> \"$TEXO_ADMISSION_TEST_LOG\"; done".into(),
            ],
            cwd: root.clone(),
            env: vec![("ENV".into(), "/dev/null".into()),("TEXO_ADMISSION_TEST_LOG".into(),root.join("input.log").to_string_lossy().into_owned())],
            login: false,
            tmux: false,
        };
        let Response::Session { session } = broker
            .create_session(kind.clone(), None, None, None, false)
            .await
            .unwrap()
        else {
            panic!("real create")
        };
        let Liveness::Hosted {
            pid,
            admission: Some(host),
            ..
        } = &session.liveness
        else {
            panic!("real host")
        };
        cleanup.pid = Some(*pid);
        let Response::RuntimeCatalog { source, .. } = broker.runtime_catalog(true).unwrap() else {
            panic!()
        };
        let a = texo_proto::runtime::Attach {
            protocol: 1,
            machine: "local".into(),
            source,
            session: session.id.to_string(),
            created: session.created_at,
            kind: "terminal".into(),
            host: host.clone(),
        };
        let socket = root.join("run/probe.sock");
        let listener = tokio::net::UnixListener::bind(&socket).unwrap();
        let service = tokio::spawn(broker.clone().serve(listener));
        async fn request(
            path: &std::path::Path,
            a: &texo_proto::runtime::Attach,
        ) -> (UnixStream, serde_json::Value) {
            let mut stream = UnixStream::connect(path).await.unwrap();
            let line =
                serde_json::json!({"seq":1,"req":"attach_runtime","session":a.session,"runtime":a});
            stream
                .write_all(format!("{line}\n").as_bytes())
                .await
                .unwrap();
            let mut data = Vec::new();
            loop {
                let mut b = [0];
                assert_eq!(stream.read(&mut b).await.unwrap(), 1);
                if b[0] == b'\n' {
                    break;
                }
                data.push(b[0]);
            }
            (stream, serde_json::from_slice(&data).unwrap())
        }
        let (mut original, reply) = request(&socket, &a).await;
        assert_eq!(reply["res"], "ok");
        // Fault channel mutates only the real owning Workspace/Store, never its JSON.
        let _ = broker
            .lock()
            .update_session(&session.id, |s| s.created_at += 1);
        broker.save().await.unwrap();
        assert_eq!(request(&socket, &a).await.1["res"], "error");
        original
            .write_all(
                &texo_proto::attach::ClientFrame::Input(b"invalid-created\n".to_vec()).to_bytes(),
            )
            .await
            .unwrap();
        let _ = broker.lock().update_session(&session.id, |s| {
            s.created_at = session.created_at;
            s.kind = SessionKind::AgentStream {
                command: vec!["/bin/cat".into()],
                cwd: root.clone(),
                env: vec![],
                login: false,
            };
        });
        broker.save().await.unwrap();
        assert_eq!(request(&socket, &a).await.1["res"], "error");
        let _ = broker.lock().update_session(&session.id, |s| s.kind = kind);
        broker.save().await.unwrap();
        assert_eq!(request(&socket, &a).await.1["res"], "error");
        // EOF is the owning broker's rejection boundary, not a timing guess.
        tokio::time::timeout(
            std::time::Duration::from_secs(5),
            original.read_to_end(&mut Vec::new()),
        )
        .await
        .unwrap()
        .unwrap();
        let original_socket = match &session.liveness {
            Liveness::Hosted { socket, .. } => socket,
            _ => unreachable!(),
        };
        let mut diagnostic = UnixStream::connect(original_socket).await.unwrap();
        diagnostic
            .write_all(
                &texo_proto::attach::ClientFrame::Input(b"after-rejection\n".to_vec()).to_bytes(),
            )
            .await
            .unwrap();
        for _ in 0..300 {
            if std::fs::read_to_string(root.join("input.log"))
                .unwrap_or_default()
                .contains("after-rejection")
            {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        let observed = std::fs::read_to_string(root.join("input.log")).unwrap();
        assert!(observed.contains("after-rejection"));
        assert!(
            !observed.contains("invalid-created"),
            "late old input reached the actual host"
        );
        drop(diagnostic);
        let current = broker.lock().sessions()[0].clone();
        assert!(matches!(
            current.liveness,
            Liveness::Hosted {
                admission: None,
                ..
            }
        ));
        assert!(matches!(
            broker
                .try_handle(Request::CloseSession {
                    session: session.id.clone()
                })
                .await
                .unwrap(),
            Response::Ok
        ));
        service.abort();
        let pid = cleanup.pid.unwrap();
        let process = rustix::process::Pid::from_raw(pid as i32).unwrap();
        for _ in 0..300 {
            if rustix::process::test_kill_process(process).is_err() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        assert!(
            rustix::process::test_kill_process(process).is_err(),
            "own host did not retire"
        );
        cleanup.pid = None;
        println!(
            "actual owning Core + host; created/kind/ABA refused; private root cleanup; host PID {pid}"
        );
    }
}
