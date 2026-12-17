//! Finite request metadata in the original Store header. Never stores a key,
//! endpoint or configuration copy. A new runtime cannot certify old work.
use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Receipt {
    pub request_id: String,
    pub runtime_epoch: String,
    pub session_id: String,
    pub outcome: String,
}
#[derive(Clone, Debug, Default, Deserialize, Serialize)]
pub struct Ledger {
    runtime_epoch: String,
    #[serde(default)]
    session_id: String,
    records: Vec<Record>,
}
#[derive(Clone, Debug, Deserialize, Serialize)]
struct Record { receipt: Receipt, fingerprint: String }
pub enum Reservation { New, Existing(Receipt) }
pub fn uuid(value: &str) -> bool {
    value.len()==36 && value.bytes().enumerate().all(|(i,c)|
        if [8,13,18,23].contains(&i) {c==b'-'} else {c.is_ascii_digit() || (b'a'..=b'f').contains(&c)})
}
pub fn fingerprint(value: &serde_json::Value) -> String {
    // The transient input is hashed only; neither its JSON nor key is retained.
    format!("{:x}",Sha256::digest(serde_json::to_vec(value).expect("JSON input")))
}
impl Ledger {
    pub fn start(&mut self, runtime: &str, session: &str) {self.runtime_epoch=runtime.into();self.session_id=session.into();self.records.clear();}
    pub fn reserve(&mut self, runtime: &str, request: &str, fingerprint: String) -> Result<Reservation> {
        ensure!(runtime==self.runtime_epoch && uuid(request),"Original configuration identity is invalid");
        if let Some(record)=self.records.iter().find(|r|r.receipt.request_id==request) {
            ensure!(record.fingerprint==fingerprint,"Original configuration request differs");
            return Ok(Reservation::Existing(record.receipt.clone()));
        }
        // Never evict an old UUID and accidentally admit its delayed replay.
        ensure!(self.records.len()<256,"Configuration receipt limit reached; reopen the runtime before new changes");
        self.records.push(Record {receipt:Receipt {request_id:request.into(),runtime_epoch:self.runtime_epoch.clone(),session_id:self.session_id.clone(),outcome:"pending".into()},fingerprint});
        Ok(Reservation::New)
    }
    pub fn query(&self,runtime:&str,request:&str)->Receipt {
        if runtime==self.runtime_epoch && let Some(r)=self.records.iter().find(|r|r.receipt.request_id==request) {return r.receipt.clone();}
        Receipt {request_id:request.into(),runtime_epoch:self.runtime_epoch.clone(),session_id:self.session_id.clone(),outcome:"unknown".into()}
    }
    pub fn settle(&mut self,runtime:&str,request:&str,outcome:&str)->Result<Receipt> {
        ensure!(runtime==self.runtime_epoch && ["applied","rejected","unknown"].contains(&outcome),"Invalid configuration receipt");
        let r=self.records.iter_mut().find(|r|r.receipt.request_id==request).ok_or_else(||anyhow::anyhow!("Original configuration request missing"))?;
        if ["applied","rejected"].contains(&r.receipt.outcome.as_str()) {return Ok(r.receipt.clone());}
        r.receipt.outcome=outcome.into();Ok(r.receipt.clone())
    }
}
#[cfg(test)] mod tests {
    use super::*;
    const ID:&str="c4f2aa1d-3cc2-4d58-b697-f13cb46b145e";
    #[test] fn duplicate_never_reexecutes_and_conflicting_payload_fails() {
        let mut ledger=Ledger::default();ledger.start("runtime-a","session-a");
        let fingerprint=fingerprint(&serde_json::json!({"api_key":"synthetic-only","model":"m"}));
        assert!(matches!(ledger.reserve("runtime-a",ID,fingerprint.clone()).unwrap(),Reservation::New));
        assert!(matches!(ledger.reserve("runtime-a",ID,fingerprint).unwrap(),Reservation::Existing(_)));
        assert!(ledger.reserve("runtime-a",ID,"changed".into()).is_err());
        assert!(!serde_json::to_string(&ledger).unwrap().contains("synthetic-only"));
        assert_eq!(ledger.settle("runtime-a",ID,"applied").unwrap().outcome,"applied");
        assert_eq!(ledger.settle("runtime-a",ID,"unknown").unwrap().outcome,"applied");
        let restored:Ledger=serde_json::from_str(&serde_json::to_string(&ledger).unwrap()).unwrap();
        assert_eq!(restored.query("runtime-a",ID).outcome,"applied");
    }
    #[test] fn pending_copied_or_restarted_state_does_not_gain_confirmation() {
        let mut original=Ledger::default();original.start("runtime-a","session-a");
        original.reserve("runtime-a",ID,"h".into()).unwrap();
        let mut copied:Ledger=serde_json::from_str(&serde_json::to_string(&original).unwrap()).unwrap();
        assert_eq!(copied.query("runtime-a",ID).outcome,"pending");
        copied.start("runtime-b","forked-session");
        assert_eq!(copied.query("runtime-a",ID).outcome,"unknown");
        assert!(copied.reserve("runtime-a",ID,"h".into()).is_err());
        assert_eq!(copied.query("runtime-b",ID).session_id,"forked-session");
    }
    #[test] fn epochs_missing_and_capacity_are_closed() {
        let mut ledger=Ledger::default();ledger.start("a","session-a");
        assert!(ledger.reserve("b",ID,"h".into()).is_err());
        assert_eq!(ledger.query("a",ID).outcome,"unknown");
        for i in 0..256 {let id=format!("{i:08x}-0000-4000-8000-000000000000");ledger.reserve("a",&id,"h".into()).unwrap();}
        assert!(ledger.reserve("a",ID,"h".into()).is_err());
        ledger.start("b","session-b");let reply=ledger.query("a",ID);
        assert_eq!(reply.outcome,"unknown");assert_eq!(reply.runtime_epoch,"b");assert_eq!(reply.session_id,"session-b");
        assert!(!uuid("../../not-a-request"));
    }
}
