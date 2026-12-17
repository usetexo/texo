//! Frozen attach metadata. Layout account identity is deliberately absent.
use serde::{Deserialize, Serialize};
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Attach {
    pub protocol: u32,
    pub machine: String,
    pub source: crate::broker::RuntimeSource,
    pub session: String,
    pub created: u64,
    pub kind: String,
    pub host: String,
}
impl Attach {
    pub fn valid(&self) -> bool {
        self.protocol == 1
            && self.source.protocol == 1
            && [
                &self.machine,
                &self.source.resource,
                &self.source.root,
                &self.source.incarnation,
                &self.session,
                &self.kind,
                &self.host,
            ]
            .iter()
            .all(|s| !s.is_empty() && s.len() <= 256 && !s.contains('\0'))
    }
    pub fn birth(&self) -> Birth {
        Birth {
            protocol: 1,
            resource: self.source.resource.clone(),
            root: self.source.root.clone(),
            session: self.session.clone(),
            created: self.created,
            kind: self.kind.clone(),
            host: self.host.clone(),
        }
    }
}
/// Broker-created host birth persists with its real Liveness, independent of a
/// future broker restart. The owning broker separately checks its incarnation.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Birth {
    pub protocol: u32,
    pub resource: String,
    pub root: String,
    pub session: String,
    pub created: u64,
    pub kind: String,
    pub host: String,
}

/// Public journal marker for a host birth, without exposing its admission value.
pub fn journal_generation(host: &str) -> String {
    use sha2::{Digest, Sha256};
    format!("{:x}", Sha256::digest(host.as_bytes()))
}

pub const JOURNAL_GENERATION_ENV: &str = "TEXO_HOST_JOURNAL_GENERATION";

/// Session presentation/query identity. Host birth grants no authority here;
/// active writes still require the complete Attach on the strict transport.
#[derive(Clone,Debug,Serialize,Deserialize,PartialEq,Eq)]
#[serde(deny_unknown_fields)]
pub struct Origin {pub protocol:u32,pub machine:String,pub source:crate::broker::RuntimeSource,pub session:String,pub created:u64,pub kind:String}
impl Origin {pub fn valid(&self)->bool{self.protocol==1&&self.source.protocol==1&&[&self.machine,&self.source.resource,&self.source.root,&self.source.incarnation,&self.session,&self.kind].iter().all(|s|!s.is_empty()&&s.len()<=256&&!s.contains('\0'))}}
impl Attach {pub fn origin(&self)->Origin{Origin{protocol:self.protocol,machine:self.machine.clone(),source:self.source.clone(),session:self.session.clone(),created:self.created,kind:self.kind.clone()}}}
