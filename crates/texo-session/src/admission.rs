//! Strict host socket: validate the original immutable birth before any history
//! or input. The legacy socket remains available to existing native clients.
use anyhow::{Context, Result, ensure};
use texo_proto::runtime::{Attach, Birth};
use std::{
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{UnixListener, UnixStream},
};
pub struct Admission {
    root: PathBuf,
    lease: texo_io::root_lease::RootLease,
    device: u64,
    inode: u64,
    birth: Birth,
}
impl Admission {
    pub fn new(root: PathBuf, birth: Birth) -> Result<Self> {
        let lease = texo_io::root_lease::RootLease::capture(&root)?;
        let meta = std::fs::metadata(&root)?;
        let value = Self {
            root,
            lease,
            device: meta.dev(),
            inode: meta.ino(),
            birth,
        };
        value.check()?;
        Ok(value)
    }
    pub fn check(&self) -> Result<()> {
        self.lease.check()?;
        let meta = std::fs::metadata(&self.root)?;
        ensure!(
            meta.dev() == self.device && meta.ino() == self.inode,
            "host root replaced"
        );
        ensure!(
            std::fs::read_to_string(self.root.join("creation-resource-id"))?.trim()
                == self.birth.resource,
            "host resource replaced"
        );
        Ok(())
    }
    pub async fn accept(self: &Arc<Self>, stream: &mut UnixStream) -> Result<Arc<Connection>> {
        ensure!(
            stream.peer_cred()?.uid() == rustix::process::getuid().as_raw(),
            "host peer owner differs"
        );
        self.check()?;
        let a: Attach = serde_json::from_slice(&line(stream).await?)?;
        ensure!(
            a.valid() && a.birth() == self.birth,
            "original host identity changed"
        );
        self.check()?;
        let connection = Arc::new(Connection {
            owner: self.clone(),
            incarnation: a.source.incarnation.clone(),
            revoked: AtomicBool::new(false),
        });
        connection.check()?;
        let mut response = serde_json::to_vec(&self.birth)?;
        response.push(b'\n');
        stream.write_all(&response).await?;
        Ok(connection)
    }
}
pub struct Connection {
    owner: Arc<Admission>,
    incarnation: String,
    revoked: AtomicBool,
}
impl Connection {
    pub fn check(&self) -> Result<()> {
        ensure!(
            !self.revoked.load(Ordering::Acquire),
            "original attach retired"
        );
        let current = || -> Result<()> {
            self.owner.check()?;
            ensure!(
                std::fs::read_to_string(self.owner.root.join("run/runtime-owner"))?
                    == self.incarnation,
                "owning broker changed"
            );
            Ok(())
        };
        let result = current();
        if result.is_err() {
            self.revoked.store(true, Ordering::Release);
        }
        result
    }
}
pub async fn line(stream: &mut UnixStream) -> Result<Vec<u8>> {
    tokio::time::timeout(std::time::Duration::from_secs(5), async {
        let mut result = Vec::new();
        loop {
            let mut b = [0u8];
            ensure!(
                stream.read(&mut b).await? == 1,
                "host admission disconnected"
            );
            if b[0] == b'\n' {
                return Ok(result);
            }
            result.push(b[0]);
            ensure!(
                result.len() <= 16384,
                "host admission metadata exceeds limit"
            );
        }
    })
    .await
    .context("host admission timeout")?
}
pub async fn next(
    guard: &Option<(UnixListener, Arc<Admission>)>,
) -> Result<(UnixStream, Arc<Admission>)> {
    if let Some((listener, admission)) = guard {
        let (stream, _) = listener.accept().await?;
        Ok((stream, admission.clone()))
    } else {
        std::future::pending().await
    }
}
pub fn socket(socket: &Path) -> PathBuf {
    socket.with_extension("a")
}
#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn old_connection_never_recovers_but_a_new_owner_can_admit_the_original_host() {
        let path = std::env::temp_dir().join(format!(
            "texo-host-admission-{}",
            texo_proto::creation::Intent::new(None, None).request_id
        ));
        std::fs::create_dir_all(path.join("run")).unwrap();
        std::fs::write(path.join("creation-resource-id"), "resource-A").unwrap();
        std::fs::write(path.join("run/runtime-owner"), "owner-A").unwrap();
        let birth = Birth {
            protocol: 1,
            resource: "resource-A".into(),
            root: "root-A".into(),
            session: "a".into(),
            created: 1,
            kind: "terminal".into(),
            host: "host-A".into(),
        };
        let owner = Arc::new(Admission::new(path.clone(), birth).unwrap());
        let old = Connection {
            owner: owner.clone(),
            incarnation: "owner-A".into(),
            revoked: AtomicBool::new(false),
        };
        old.check().unwrap();
        std::fs::write(path.join("run/runtime-owner"), "owner-B").unwrap();
        assert!(old.check().is_err());
        std::fs::write(path.join("run/runtime-owner"), "owner-A").unwrap();
        assert!(old.check().is_err());
        std::fs::write(path.join("run/runtime-owner"), "owner-C").unwrap();
        let current = Connection {
            owner,
            incarnation: "owner-C".into(),
            revoked: AtomicBool::new(false),
        };
        current.check().unwrap();
        std::fs::remove_dir_all(path).unwrap();
    }
}
