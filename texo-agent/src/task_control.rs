//! Human background controls. This journal records delivery, never task ownership.
//! A reserved/admitted command is queried by ID after uncertainty, never replayed.
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fs::File,
    io::Write,
    path::{Path, PathBuf},
};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Origin {
    pub window: String,
    pub source: String,
    pub created: String,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Pending {
    pub id: String,
    pub kind: String,
    pub seq: u64,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Request {
    pub request_id: String,
    pub runtime_epoch: String,
    pub origin: Origin,
    pub task_id: String,
    pub task_instance: String,
    pub task_generation: u64,
    pub action: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending: Option<Pending>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub decision: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answers: Option<BTreeMap<String, String>>,
}
/// Constructed only when the child actually consumes the guarded input. Never
/// accepted as an input field on legacy approval/user_input commands.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Consumption {
    pub request_id: String,
    pub runtime_epoch: String,
    pub task_instance: String,
    pub pending: Pending,
    pub payload_sha256: String,
}
impl Consumption {
    pub fn of(request: &Request) -> Result<Self> {
        use sha2::{Digest, Sha256};
        ensure!(
            request.action == "task_reply",
            "Consumption proof requires an original reply"
        );
        Ok(Self {
            request_id: request.request_id.clone(),
            runtime_epoch: request.runtime_epoch.clone(),
            task_instance: request.task_instance.clone(),
            pending: request
                .pending
                .clone()
                .context("Missing consumed pending")?,
            payload_sha256: format!("{:x}", Sha256::digest(serde_json::to_vec(request)?)),
        })
    }
    pub fn matches(&self, request: &Request) -> bool {
        Self::of(request).is_ok_and(|expected| &expected == self)
    }
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct Receipt {
    #[serde(default)]
    pub receipt_version: u32,
    pub request: Request,
    pub phase: String,
    pub detail: String,
}
pub fn valid_id(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}
impl Request {
    pub fn validate(&self) -> Result<()> {
        ensure!(
            valid_id(&self.request_id)
                && valid_id(&self.runtime_epoch)
                && valid_id(&self.task_instance),
            "Invalid control identity"
        );
        ensure!(
            [
                &self.origin.window,
                &self.origin.source,
                &self.origin.created
            ]
            .iter()
            .all(|s| !s.is_empty() && s.len() <= 2048 && !s.contains('\0')),
            "Invalid control origin"
        );
        ensure!(
            self.task_id.starts_with("task-")
                && self.task_id.len() == 37
                && self.task_id[5..].bytes().all(|b| b.is_ascii_hexdigit()),
            "Invalid task ID"
        );
        ensure!(
            serde_json::to_vec(self)?.len() <= 65536,
            "Control input exceeds 64 KiB"
        );
        ensure!(self.task_generation > 0, "Invalid task generation");
        match self.action.as_str() {
            "task_send" => ensure!(
                self.pending
                    .as_ref()
                    .is_none_or(|p| p.kind == "approval_required" && valid_id(&p.id) && p.seq > 0)
                    && self.decision.is_none()
                    && self.answers.is_none()
                    && self
                        .text
                        .as_ref()
                        .is_some_and(|s| !s.trim().is_empty() && s.len() <= 32768),
                "Invalid task_send fields"
            ),
            "task_stop" => ensure!(
                self.pending.is_none()
                    && self.text.is_none()
                    && self.decision.is_none()
                    && self.answers.is_none(),
                "Invalid task_stop fields"
            ),
            "task_reply" => {
                let p = self
                    .pending
                    .as_ref()
                    .context("Missing original pending identity")?;
                ensure!(
                    valid_id(&p.id) && p.seq > 0 && self.text.is_none(),
                    "Invalid pending identity"
                );
                if p.kind == "approval_required" {
                    ensure!(
                        matches!(self.decision.as_deref(), Some("allow_once" | "deny"))
                            && self.answers.is_none(),
                        "Only explicit allow_once or deny is permitted"
                    );
                } else {
                    ensure!(
                        p.kind == "user_input_required"
                            && self.decision.is_none()
                            && self.answers.as_ref().is_some_and(|a| !a.is_empty()
                                && a.len() <= 10
                                && a.iter().all(|(k, v)| !k.is_empty()
                                    && k.len() <= 4000
                                    && !v.trim().is_empty()
                                    && v.len() <= 32768)),
                        "Invalid answer fields"
                    );
                }
            }
            _ => anyhow::bail!("Unknown task control action"),
        }
        Ok(())
    }
    pub fn input(&self) -> Value {
        match self.action.as_str() {
            "task_send" => json!({"type":"prompt","text":self.text,"request_id":self.request_id}),
            "task_stop" => json!({"type":"cancel"}),
            _ if self.decision.is_some() => {
                json!({"type":"approval","approval_id":self.pending.as_ref().unwrap().id,"decision":self.decision})
            }
            _ => {
                json!({"type":"user_input","request_id":self.pending.as_ref().unwrap().id,"answers":self.answers})
            }
        }
    }
    pub fn check_task(&self, t: &crate::jobs::Status) -> Result<()> {
        ensure!(
            t.id == self.task_id
                && t.control_version == Some(3)
                && t.control_instance.as_ref() == Some(&self.task_instance)
                && t.generation == self.task_generation,
            "Task identity changed; original command was not dispatched"
        );
        ensure!(
            matches!(
                t.state.as_str(),
                "starting" | "running" | "waiting" | "idle"
            ),
            "Task is not live"
        );
        if let Some(wanted) = &self.pending {
            let p = t
                .pending
                .as_ref()
                .context("Original pending request is no longer active")?;
            let id = p["approval_id"]
                .as_str()
                .or_else(|| p["request_id"].as_str());
            ensure!(
                id == Some(wanted.id.as_str())
                    && p["type"] == wanted.kind
                    && p["seq"] == wanted.seq,
                "Original pending request changed"
            );
        } else if self.action == "task_send" {
            ensure!(
                t.pending.is_none(),
                "Task is waiting for a specific request; use its reply"
            );
        }
        Ok(())
    }
}
impl Receipt {
    pub fn new(request: Request, phase: &str, detail: impl Into<String>) -> Self {
        Self {
            receipt_version: 3,
            request,
            phase: phase.into(),
            detail: detail.into().chars().take(2000).collect(),
        }
    }
    pub fn terminal(&self) -> bool {
        matches!(self.phase.as_str(), "confirmed" | "rejected")
    }
}
fn directory(root: &Path) -> PathBuf {
    root.join("task-control-receipts")
}
fn path(root: &Path, id: &str) -> Result<PathBuf> {
    ensure!(valid_id(id), "Invalid request ID");
    Ok(directory(root).join(format!("{id}.json")))
}
pub fn read(root: &Path, id: &str) -> Result<Option<Receipt>> {
    let path = path(root, id)?;
    if !path.try_exists()? {
        return Ok(None);
    }
    ensure!(!path.is_symlink(), "Receipt must not be a symlink");
    let mut value: Receipt = serde_json::from_slice(&std::fs::read(path)?)?;
    if value.phase == "confirmed"
        && (value.request.action == "task_reply" && value.receipt_version < 2
            || value.request.action == "task_stop" && value.receipt_version < 3)
    {
        value.phase = "unknown".into();
        value.detail="Legacy control receipt has no original consumption identity; inspect the original control, never replay it".into();
    }
    Ok(Some(value))
}
pub fn save(root: &Path, r: &Receipt) -> Result<()> {
    let dir = directory(root);
    ensure!(!dir.is_symlink(), "Invalid receipt directory");
    crate::workspace::private_dir(&dir)?;
    let mut f = tempfile::NamedTempFile::new_in(&dir)?;
    f.write_all(&serde_json::to_vec(r)?)?;
    f.as_file().sync_all()?;
    f.persist(path(root, &r.request.request_id)?)
        .map_err(|e| e.error)?;
    File::open(dir)?.sync_all()?;
    Ok(())
}
/// Must be called by the single owning runtime/supervisor before any IO.
pub fn reserve(root: &Path, r: &Request) -> Result<(Receipt, bool)> {
    r.validate()?;
    if let Some(old) = read(root, &r.request_id)? {
        ensure!(
            &old.request == r,
            "Request ID already reserved with a different payload"
        );
        return Ok((old, false));
    }
    let receipt = Receipt::new(
        r.clone(),
        "reserved",
        "Reserved durably; execution is not confirmed",
    );
    save(root, &receipt)?;
    Ok((receipt, true))
}
pub fn all(root: &Path) -> Result<Vec<Receipt>> {
    let dir = directory(root);
    if !dir.try_exists()? {
        return Ok(vec![]);
    }
    ensure!(!dir.is_symlink(), "Invalid receipt directory");
    let mut out = vec![];
    for entry in std::fs::read_dir(dir)? {
        let entry = entry?;
        if entry.path().extension().is_some_and(|e| e == "json") {
            let id = entry
                .path()
                .file_stem()
                .and_then(|s| s.to_str())
                .map(str::to_owned)
                .context("Invalid receipt filename")?;
            if let Some(receipt) = read(root, &id)? {
                out.push(receipt);
            }
        }
    }
    Ok(out)
}
/// One supervisor owns admission. Persist before IO; duplicates never invoke the
/// writer, including after a failed write. No task state is inferred here.
pub async fn deliver<W: tokio::io::AsyncWrite + Unpin>(
    root: &Path,
    status: &crate::jobs::Status,
    request: &Request,
    writer: &mut W,
) -> Result<(Receipt, bool)> {
    use tokio::io::AsyncWriteExt;
    let (saved, fresh) = reserve(root, request)?;
    if !fresh {
        return Ok((saved, false));
    }
    if let Err(error) = request
        .check_task(status)
        .and_then(|_| check_admission(root, request))
    {
        let rejected = Receipt::new(request.clone(), "rejected", error.to_string());
        save(root, &rejected)?;
        return Ok((rejected, false));
    }
    let admitted = Receipt::new(
        request.clone(),
        "admitted",
        "Worker admitted the control; child consumption is not confirmed",
    );
    save(root, &admitted)?;
    if request.action == "task_stop" && status.state == "idle" {
        writer.shutdown().await?;
    } else {
        writer
            .write_all(
                format!(
                    "{}\n",
                    json!({"type":"task_worker_control","request":request})
                )
                .as_bytes(),
            )
            .await?;
    }
    Ok((admitted, true))
}
/// Child events are evidence only for the exact in-flight request. No status inference.
pub fn observe(root: &Path, event: &Value, instance: &str) -> Result<()> {
    for mut r in all(root)? {
        if r.phase != "admitted" || r.request.task_instance != instance {
            continue;
        }
        let matched = match r.request.action.as_str() {
            "task_send" => {
                event["type"] == "user_message" && event["request_id"] == r.request.request_id
            }
            "task_reply" => {
                serde_json::from_value::<Consumption>(event["consumed_control"].clone())
                    .is_ok_and(|proof| proof.matches(&r.request))
                    && r.request.pending.as_ref().is_some_and(|p| {
                        event["seq"].as_u64().is_some_and(|seq| seq > p.seq)
                            && if p.kind == "approval_required" {
                                event["type"] == "approval_resolved"
                                    && event["approval_id"] == p.id
                                    && event["decision"].as_str() == r.request.decision.as_deref()
                            } else {
                                event["type"] == "user_input_resolved"
                                    && event["request_id"] == p.id
                            }
                    })
            }
            _ => false,
        };
        if event["type"] == "task_control_worker_rejected"
            && event["request_id"] == r.request.request_id
        {
            r.phase = "rejected".into();
            r.detail = event["message"]
                .as_str()
                .unwrap_or("Worker rejected original input")
                .into();
            save(root, &r)?;
            continue;
        }
        if let Some(p) = &r.request.pending {
            let resolved = event["seq"].as_u64().is_some_and(|seq| seq > p.seq)
                && (p.kind == "approval_required"
                    && event["type"] == "approval_resolved"
                    && event["approval_id"] == p.id
                    || p.kind == "user_input_required"
                        && event["type"] == "user_input_resolved"
                        && event["request_id"] == p.id);
            if resolved && (!matched || event["cancelled"] == true || event["timed_out"] == true) {
                r.phase = "rejected".into();
                r.detail="Original pending request resolved without this control; no replacement request was answered".into();
                save(root, &r)?;
                continue;
            }
        }
        if matched {
            r.receipt_version = 2;
            r.phase = "confirmed".into();
            r.detail="Original input acknowledged by the worker runtime; task execution completion is not asserted".into();
            save(root, &r)?;
        }
    }
    Ok(())
}

/// Only the supervisor's real v1 stop handler supplies `handled`. A legacy stop,
/// a stale admitted journal, or an unrelated child exit cannot stand in for it.
pub fn finish_stops(root:&Path,instance:&str,handled:Option<&Request>,exited:bool)->Result<()> {
    for mut r in all(root)? {
        if r.phase!="admitted" || r.request.action!="task_stop" || r.request.task_instance!=instance {continue;}
        if exited && handled==Some(&r.request) {
            r.phase="confirmed".into();r.receipt_version=3;
            r.detail="Original stop handled by this supervisor and its child process exited; no task completion is asserted".into();
        } else {
            r.phase=if exited {"rejected"}else{"unknown"}.into();
            r.detail=if exited {"Worker exited without this original stop being handled; no control success is inferred"}else{"Original worker exit is not confirmed; query this request only"}.into();
        }
        save(root,&r)?;
    }
    Ok(())
}
pub fn reconcile(root: &Path, tasks: &Path) -> Result<Vec<Receipt>> {
    let mut changed = vec![];
    for old in all(root)? {
        if old.terminal() {
            continue;
        }
        if let Some(next) = crate::jobs::control_receipt(tasks, &old.request)?
            && next != old
        {
            save(root, &next)?;
            changed.push(next);
        }
    }
    Ok(changed)
}
pub async fn dispatch(root: &Path, tasks: &Path, epoch: &str, request: Request) -> Result<Receipt> {
    let (mut saved, fresh) = reserve(root, &request)?;
    if !fresh {
        if let Some(worker) = crate::jobs::control_receipt(tasks, &request)? {
            save(root, &worker)?;
            saved = worker;
        }
        return Ok(saved);
    }
    let checked = (|| -> Result<()> {
        ensure!(
            request.runtime_epoch == epoch,
            "Runtime epoch changed; control was not dispatched"
        );
        request.check_task(&crate::jobs::status(tasks, &request.task_id)?)
    })();
    if let Err(e) = checked {
        saved = Receipt::new(request, "rejected", e.to_string());
        save(root, &saved)?;
        return Ok(saved);
    }
    // Once dispatch begins any transport/protocol failure is unknown, never retry.
    saved = match crate::jobs::reliable_control(tasks, &request).await {
        Ok(value) => match serde_json::from_value::<Receipt>(value) {
            Ok(r) if r.request == request => r,
            _ => Receipt::new(
                request,
                "unknown",
                "Worker receipt not confirmed; query the original request ID",
            ),
        },
        Err(e) => Receipt::new(request, "unknown", e.to_string()),
    };
    save(root, &saved)?;
    Ok(saved)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn request() -> Request {
        Request {
            request_id: "control-a".into(),
            runtime_epoch: "runtime-a".into(),
            origin: Origin {
                window: "window-a".into(),
                source: "local/session-a".into(),
                created: "123".into(),
            },
            task_id: format!("task-{:032x}", 9),
            task_instance: "worker-a".into(),
            task_generation: 3,
            action: "task_send".into(),
            pending: None,
            text: Some("continue this private task".into()),
            decision: None,
            answers: None,
        }
    }
    fn status(r: &Request) -> crate::jobs::Status {
        serde_json::from_value(json!({"id":r.task_id,"state":"idle","prompt":"original","last_message":"","pending":null,"pid":null,"generation":r.task_generation,"control_instance":r.task_instance,"control_version":3})).unwrap()
    }
    #[test]
    fn reserve_is_durable_exact_and_never_readmits_duplicate() {
        let d = tempfile::tempdir().unwrap();
        let r = request();
        assert!(reserve(d.path(), &r).unwrap().1);
        assert!(!reserve(d.path(), &r).unwrap().1);
        assert_eq!(read(d.path(), &r.request_id).unwrap().unwrap().request, r);
        let mut changed = r.clone();
        changed.text = Some("different".into());
        assert!(reserve(d.path(), &changed).is_err());
        assert_eq!(read(d.path(), &r.request_id).unwrap().unwrap().request, r);
    }
    #[test]
    fn precise_actions_and_permission_ceiling() {
        let mut r = request();
        assert!(r.validate().is_ok());
        r.action = "shell".into();
        assert!(r.validate().is_err());
        r.action = "task_reply".into();
        r.text = None;
        r.pending = Some(Pending {
            id: "approval-a".into(),
            kind: "approval_required".into(),
            seq: 7,
        });
        r.decision = Some("allow_session".into());
        assert!(r.validate().is_err());
        r.decision = Some("allow_once".into());
        assert!(r.validate().is_ok());
        let mut value = serde_json::to_value(&r).unwrap();
        value["path"] = json!("/tmp/any");
        assert!(serde_json::from_value::<Request>(value).is_err());
    }
    #[test]
    fn instance_generation_and_pending_seq_guard_late_a_b_a() {
        let mut r = request();
        let mut t = status(&r);
        assert!(r.check_task(&t).is_ok());
        t.control_instance = Some("worker-b".into());
        assert!(r.check_task(&t).is_err());
        t = status(&r);
        t.generation += 1;
        assert!(r.check_task(&t).is_err());
        t = status(&r);
        r.action = "task_reply".into();
        r.text = None;
        r.pending = Some(Pending {
            id: "same-a".into(),
            kind: "approval_required".into(),
            seq: 11,
        });
        r.decision = Some("deny".into());
        t.pending = Some(json!({"type":"approval_required","approval_id":"same-a","seq":13}));
        assert!(r.check_task(&t).is_err());
        t.pending.as_mut().unwrap()["seq"] = json!(11);
        assert!(r.check_task(&t).is_ok());
        t.control_version = None;
        assert!(r.check_task(&t).is_err());
    }
    #[test]
    fn admitted_is_not_confirmed_by_socket_status_or_unrelated_event() {
        let d = tempfile::tempdir().unwrap();
        let r = request();
        save(d.path(), &Receipt::new(r.clone(), "admitted", "written")).unwrap();
        for e in [
            json!({"type":"turn_completed"}),
            json!({"type":"user_message","request_id":"another"}),
            json!({"type":"notice","message":"done"}),
        ] {
            observe(d.path(), &e, "worker-a").unwrap();
            assert_eq!(
                read(d.path(), &r.request_id).unwrap().unwrap().phase,
                "admitted"
            );
        }
        observe(
            d.path(),
            &json!({"type":"user_message","request_id":r.request_id}),
            "worker-a",
        )
        .unwrap();
        assert_eq!(
            read(d.path(), &r.request_id).unwrap().unwrap().phase,
            "confirmed"
        );
    }
    #[test]
    fn reply_requires_newer_original_resolution_and_rejection_is_durable() {
        let d = tempfile::tempdir().unwrap();
        let mut r = request();
        r.action = "task_reply".into();
        r.pending = Some(Pending {
            id: "q".into(),
            kind: "user_input_required".into(),
            seq: 20,
        });
        r.text = None;
        r.answers = Some(BTreeMap::from([("answer".into(), "my answer".into())]));
        save(d.path(), &Receipt::new(r.clone(), "admitted", "pending")).unwrap();
        observe(
            d.path(),
            &json!({"type":"user_input_resolved","request_id":"q","seq":19}),
            "worker-a",
        )
        .unwrap();
        assert_eq!(
            read(d.path(), &r.request_id).unwrap().unwrap().phase,
            "admitted"
        );
        observe(d.path(),&json!({"type":"task_control_worker_rejected","request_id":r.request_id,"message":"original pending changed"}),"worker-a").unwrap();
        assert_eq!(
            read(d.path(), &r.request_id).unwrap().unwrap().phase,
            "rejected"
        );
    }
    #[test]
    fn concurrent_clients_cannot_share_one_resolution() {
        let d = tempfile::tempdir().unwrap();
        let a = request();
        save(d.path(), &Receipt::new(a.clone(), "admitted", "awaiting")).unwrap();
        let mut b = a.clone();
        b.request_id = "another-window".into();
        assert!(check_admission(d.path(), &b).is_err());
        b.task_instance = "replacement-worker".into();
        assert!(check_admission(d.path(), &b).is_ok());
    }
    #[test]
    fn timeout_or_other_decision_is_not_confirmation_of_this_control() {
        let d = tempfile::tempdir().unwrap();
        let mut r = request();
        r.action = "task_reply".into();
        r.text = None;
        r.pending = Some(Pending {
            id: "original".into(),
            kind: "approval_required".into(),
            seq: 10,
        });
        r.decision = Some("allow_once".into());
        save(d.path(), &Receipt::new(r.clone(), "admitted", "awaiting")).unwrap();
        observe(d.path(),&json!({"type":"approval_resolved","approval_id":"original","decision":"deny","seq":11}),"worker-a").unwrap();
        assert_eq!(
            read(d.path(), &r.request_id).unwrap().unwrap().phase,
            "rejected"
        );
    }
    fn reply(kind: &str, decision: Option<&str>) -> Request {
        let mut r = request();
        r.action = "task_reply".into();
        r.text = None;
        r.pending = Some(Pending {
            id: "same-pending".into(),
            kind: kind.into(),
            seq: 10,
        });
        r.decision = decision.map(str::to_owned);
        if decision.is_none() {
            r.answers = Some(BTreeMap::from([(
                "answer".into(),
                "original answer".into(),
            )]));
        }
        r
    }
    struct NoChildWrite;
    impl tokio::io::AsyncWrite for NoChildWrite {
        fn poll_write(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
            _: &[u8],
        ) -> std::task::Poll<std::io::Result<usize>> {
            std::task::Poll::Ready(Err(std::io::Error::other(
                "private admission-before-child failure",
            )))
        }
        fn poll_flush(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::task::Poll::Ready(Ok(()))
        }
        fn poll_shutdown(
            self: std::pin::Pin<&mut Self>,
            _: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::task::Poll::Ready(Ok(()))
        }
    }
    #[tokio::test]
    async fn admission_without_child_input_cannot_borrow_legacy_same_decision_or_other_answer() {
        for (kind, decision) in [
            ("approval_required", Some("allow_once")),
            ("user_input_required", None),
        ] {
            let d = tempfile::tempdir().unwrap();
            let r = reply(kind, decision);
            let mut t = status(&r);
            t.state = "waiting".into();
            t.pending = Some(
                json!({"approval_id":r.pending.as_ref().unwrap().id,"request_id":r.pending.as_ref().unwrap().id,"type":kind,"seq":10}),
            );
            assert!(deliver(d.path(), &t, &r, &mut NoChildWrite).await.is_err());
            assert_eq!(
                read(d.path(), &r.request_id).unwrap().unwrap().phase,
                "admitted"
            );
            let event = if decision.is_some() {
                json!({"type":"approval_resolved","seq":11,"approval_id":"same-pending","decision":"allow_once"})
            } else {
                json!({"type":"user_input_resolved","seq":11,"request_id":"same-pending","answers":{"answer":"somebody else's answer"}})
            };
            observe(d.path(), &event, "worker-a").unwrap();
            assert_eq!(
                read(d.path(), &r.request_id).unwrap().unwrap().phase,
                "rejected"
            );
        }
    }
    #[test]
    fn only_exact_child_consumption_confirms_allow_deny_and_answer() {
        for (kind, decision) in [
            ("approval_required", Some("allow_once")),
            ("approval_required", Some("deny")),
            ("user_input_required", None),
        ] {
            let d = tempfile::tempdir().unwrap();
            let r = reply(kind, decision);
            save(d.path(), &Receipt::new(r.clone(), "admitted", "pending")).unwrap();
            let proof = Consumption::of(&r).unwrap();
            let event = if let Some(decision) = decision {
                json!({"type":"approval_resolved","seq":11,"approval_id":"same-pending","decision":decision,"consumed_control":proof})
            } else {
                json!({"type":"user_input_resolved","seq":11,"request_id":"same-pending","cancelled":false,"consumed_control":proof})
            };
            observe(d.path(), &event, "worker-a").unwrap();
            let saved = read(d.path(), &r.request_id).unwrap().unwrap();
            assert_eq!(saved.phase, "confirmed");
            assert_eq!(saved.receipt_version, 2);
            observe(d.path(), &event, "worker-a").unwrap();
            assert_eq!(read(d.path(), &r.request_id).unwrap().unwrap(), saved);
        }
    }
    #[test]
    fn proof_for_another_uuid_payload_epoch_instance_or_pending_cannot_confirm() {
        for change in [
            "request_id",
            "runtime_epoch",
            "task_instance",
            "pending",
            "payload_sha256",
        ] {
            let d = tempfile::tempdir().unwrap();
            let r = reply("user_input_required", None);
            save(d.path(), &Receipt::new(r.clone(), "admitted", "pending")).unwrap();
            let mut proof = serde_json::to_value(Consumption::of(&r).unwrap()).unwrap();
            if change == "pending" {
                proof["pending"]["seq"] = json!(12);
            } else {
                proof[change] = json!("other");
            }
            observe(d.path(),&json!({"type":"user_input_resolved","seq":20,"request_id":"same-pending","consumed_control":proof}),"worker-a").unwrap();
            assert_ne!(
                read(d.path(), &r.request_id).unwrap().unwrap().phase,
                "confirmed"
            );
        }
    }
    #[test]
    fn cancellation_timeout_and_old_unproven_receipts_preserve_unconfirmed_control() {
        for flag in ["cancelled", "timed_out"] {
            let d = tempfile::tempdir().unwrap();
            let r = reply("user_input_required", None);
            save(d.path(), &Receipt::new(r.clone(), "admitted", "pending")).unwrap();
            let mut e = json!({"type":"user_input_resolved","seq":11,"request_id":"same-pending","consumed_control":Consumption::of(&r).unwrap()});
            e[flag] = json!(true);
            observe(d.path(), &e, "worker-a").unwrap();
            assert_eq!(
                read(d.path(), &r.request_id).unwrap().unwrap().phase,
                "rejected"
            );
        }
        let d = tempfile::tempdir().unwrap();
        let r = reply("approval_required", Some("allow_once"));
        let mut old = Receipt::new(r.clone(), "confirmed", "old unsafe version");
        old.receipt_version = 0;
        save(d.path(), &old).unwrap();
        assert_eq!(
            read(d.path(), &r.request_id).unwrap().unwrap().phase,
            "unknown"
        );
    }
    #[test]
    fn stop_exit_requires_the_actual_original_supervisor_handler() {
        for actual in [false,true] {
            let d=tempfile::tempdir().unwrap();let mut r=request();r.action="task_stop".into();r.text=None;
            save(d.path(),&Receipt::new(r.clone(),"admitted","crash before stop dispatch")).unwrap();
            finish_stops(d.path(),"worker-a",actual.then_some(&r),true).unwrap();
            let saved=read(d.path(),&r.request_id).unwrap().unwrap();
            assert_eq!(saved.phase,if actual {"confirmed"}else{"rejected"});
            if actual {assert_eq!(saved.receipt_version,3);}
        }
        let d=tempfile::tempdir().unwrap();let mut r=request();r.action="task_stop".into();r.text=None;
        let mut old=Receipt::new(r.clone(),"confirmed","old worker exit inference");old.receipt_version=2;save(d.path(),&old).unwrap();
        assert_eq!(read(d.path(),&r.request_id).unwrap().unwrap().phase,"unknown");
        save(d.path(),&Receipt::new(r.clone(),"admitted","awaiting real exit")).unwrap();
        finish_stops(d.path(),"worker-a",Some(&r),false).unwrap();assert_eq!(read(d.path(),&r.request_id).unwrap().unwrap().phase,"unknown");
    }
    #[test]
    fn legacy_inputs_cannot_supply_a_consumption_proof() {
        assert!(serde_json::from_value::<crate::protocol::Input>(json!({"type":"approval","approval_id":"same-pending","decision":"allow_once","consumed_control":{"request_id":"forged"}})).is_err());
        assert!(serde_json::from_value::<crate::protocol::Input>(json!({"type":"user_input","request_id":"same-pending","answers":{"answer":"another"},"consumed_control":{"request_id":"forged"}})).is_err());
    }
    #[test]
    fn replacement_worker_events_cannot_confirm_original_instance() {
        let d = tempfile::tempdir().unwrap();
        let r = request();
        save(
            d.path(),
            &Receipt::new(r.clone(), "admitted", "awaiting old worker"),
        )
        .unwrap();
        observe(
            d.path(),
            &json!({"type":"user_message","request_id":r.request_id}),
            "replacement-worker",
        )
        .unwrap();
        assert_eq!(
            read(d.path(), &r.request_id).unwrap().unwrap().phase,
            "admitted"
        );
    }
    #[test]
    fn disk_failure_blocks_reservation_and_path_identity_is_bounded() {
        let d = tempfile::tempdir().unwrap();
        std::fs::write(d.path().join("task-control-receipts"), b"not a directory").unwrap();
        assert!(reserve(d.path(), &request()).is_err());
        assert!(read(d.path(), "../escape").is_err());
    }
    #[tokio::test]
    async fn epoch_rejection_is_queryable_and_does_not_dispatch() {
        let d = tempfile::tempdir().unwrap();
        let r = request();
        let result = dispatch(d.path(), d.path(), "runtime-b", r.clone())
            .await
            .unwrap();
        assert_eq!(result.phase, "rejected");
        assert!(!reserve(d.path(), &r).unwrap().1);
        assert_eq!(
            dispatch(d.path(), d.path(), "runtime-a", r)
                .await
                .unwrap()
                .phase,
            "rejected"
        );
    }
    #[tokio::test]
    async fn lost_dispatch_and_restart_never_replay_original_id() {
        let d = tempfile::tempdir().unwrap();
        let r = request();
        reserve(d.path(), &r).unwrap(); // crash before dispatch
        let result = dispatch(d.path(), d.path(), &r.runtime_epoch, r.clone())
            .await
            .unwrap();
        assert_eq!(result.phase, "reserved");
        assert_eq!(result.request, r);
    }
}

/// Serialize unconfirmed controls at the worker, across clients and parent restarts.
pub fn check_admission(root: &Path, r: &Request) -> Result<()> {
    ensure!(
        !all(root)?
            .iter()
            .any(|old| old.request.request_id != r.request_id
                && old.request.task_instance == r.task_instance
                && !old.terminal()),
        "Another original control is unconfirmed for this worker; query it before issuing another control"
    );
    Ok(())
}
