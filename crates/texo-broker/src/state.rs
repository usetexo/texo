//!
//!

use std::{collections::BTreeMap, path::Path};

use anyhow::{Context, Result};
use texo_proto::{Liveness, Session, SessionId, SessionKind, SessionState};
use texo_proto::model::TerminalProgress;
use serde::{Deserialize, Serialize};

#[derive(Default, Serialize, Deserialize)]
pub struct Workspace {
    #[serde(default)]
    sessions: Vec<Session>,
    ///
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    retained: Vec<serde_json::Value>,
    /// Only noncanonical rows need an original/known pair for preserving newer
    /// fields. Canonical rows are already fully represented by `sessions`.
    #[serde(skip)]
    originals: BTreeMap<String, (serde_json::Value, serde_json::Value)>,
    #[serde(skip)]
    dirty: BTreeMap<String, u64>,
    #[serde(skip)]
    generation: u64,
    /// Concurrency metadata, not a second touched-file ledger. Same-path hooks
    /// must invalidate an observation even when Session's serialized value is
    /// unchanged. Broker's random epoch invalidates it across process restarts.
    #[serde(skip)]
    touched_generation: u64,
    #[serde(skip)]
    touched_observations: BTreeMap<SessionId, (u64, Option<texo_proto::model::FileChangeCursor>)>,
}

///
///
#[must_use]
pub enum Update {
    Missing,
    Unchanged,
    Changed(Box<Session>),
}

///
fn persisted(session: &Session) -> serde_json::Result<serde_json::Value> {
    let mut value = serde_json::to_value(session)?;
    if let Some(map) = value.as_object_mut() {
        map.remove("progress");
    }
    Ok(value)
}

impl Workspace {
    /// Import the frozen JSON once, then read SQLite exclusively. A damaged or
    /// newer database is an error; starting with an empty ledger loses sessions.
    pub fn load(path: &Path) -> Result<Self> {
        let db = open_store(path)?;
        let mut ws = Self::default();
        for (id, bytes) in texo_storage::rows(db.connection(), "sessions")? {
            let value: serde_json::Value = serde_json::from_slice(&bytes)?;
            match serde_json::from_value::<Session>(value.clone()) {
                Ok(session) => {
                    let known = persisted(&session)?;
                    ws.remember_original(id, value, known);
                    ws.sessions.push(session);
                }
                Err(_) => ws.retained.push(value),
            }
        }
        Ok(ws)
    }

    fn remember_original(&mut self, id: String, raw: serde_json::Value, known: serde_json::Value) {
        if raw == known {
            self.originals.remove(&id);
        } else {
            self.originals.insert(id, (raw, known));
        }
    }

    fn mark(&mut self, id: &SessionId) {
        self.generation += 1;
        self.dirty.insert(id.to_string(), self.generation);
    }

    pub fn pending(&self) -> Result<Batch> {
        let mut rows = Vec::new();
        for (id, generation) in &self.dirty {
            let value = self
                .sessions
                .iter()
                .find(|s| s.id.to_string() == *id)
                .map(|s| -> Result<_> {
                    let known = persisted(s)?;
                    let raw = match self.originals.get(id) {
                        Some((raw, old)) => texo_storage::preserve_fields(raw, old, &known),
                        None => known.clone(),
                    };
                    Ok((raw, known))
                })
                .transpose()?;
            rows.push((id.clone(), *generation, value));
        }
        Ok(Batch { rows })
    }

    /// A concurrent change made during SQLite IO remains dirty for the next save.
    pub fn committed(&mut self, batch: Batch) {
        for (id, generation, value) in batch.rows {
            if self.dirty.get(&id) == Some(&generation) {
                self.dirty.remove(&id);
            }
            if let Some((raw, known)) = value {
                self.remember_original(id, raw, known);
            } else {
                self.originals.remove(&id);
            }
        }
    }

    /// Legacy-format snapshot for compatibility tests; hot saves use `Batch`.
    #[cfg(test)]
    pub fn snapshot_json(&self) -> Result<String> {
        serde_json::to_string_pretty(self).context("序列化工作区失败")
    }

    pub fn sessions(&self) -> &[Session] {
        &self.sessions
    }

    pub fn insert_session(&mut self, session: Session) {
        self.mark(&session.id);
        self.touch_event(&session.id);
        self.sessions.push(session);
    }

    pub fn remove_session(&mut self, id: &SessionId) -> Option<Session> {
        let i = self.sessions.iter().position(|s| s.id == *id)?;
        let session = self.sessions.remove(i);
        self.mark(id);
        self.touched_observations.remove(id);
        Some(session)
    }

    pub fn touched_observation(&self, id: &SessionId) -> (u64, Option<texo_proto::model::FileChangeCursor>) {
        self.touched_observations.get(id).cloned().unwrap_or_default()
    }

    fn touch_event(&mut self, id: &SessionId) {
        self.touched_generation = self.touched_generation.checked_add(1).expect("touched generation exhausted");
        self.touched_observations.entry(id.clone()).or_default().0 = self.touched_generation;
    }

    pub fn observe_touched_cursor(&mut self, id: &SessionId, cursor: texo_proto::model::FileChangeCursor) {
        if self.touched_observations.get(id).and_then(|v| v.1.as_ref()) == Some(&cursor) { return; }
        self.touch_event(id);
        self.touched_observations.get_mut(id).unwrap().1 = Some(cursor);
    }

    /// Accepted evidence has an identity even when its paths equal the last
    /// report. Ignored/replayed/wrong-thread callbacks do not advance it.
    pub fn update_touched_session(&mut self, id: &SessionId, f: impl FnOnce(&mut Session) -> bool) -> Update {
        let mut accepted = false;
        let before = self.touched_observation(id).0;
        let update = self.update_session(id, |s| accepted = f(s));
        if accepted && self.touched_observation(id).0 == before { self.touch_event(id); }
        update
    }

    pub fn update_session(&mut self, id: &SessionId, f: impl FnOnce(&mut Session)) -> Update {
        let Some(s) = self.sessions.iter_mut().find(|s| s.id == *id) else {
            return Update::Missing;
        };
        let before = s.clone();
        f(s);
        // created/kind/socket/PID cannot inherit the old host's admission proof.
        // Actual spawn/resume supplies a new proof; an owner-side replacement
        // without that birth is read-only, even if its fields later return A.
        if let (Liveness::Hosted{socket:old_socket,pid:old_pid,admission:Some(old)},Liveness::Hosted{socket,pid,admission})=(&before.liveness,&mut s.liveness) {
            if admission.as_ref()==Some(old)&&(before.created_at!=s.created_at||before.kind.tag()!=s.kind.tag()||socket!=old_socket||pid!=old_pid){*admission=None;}
        }

        if let (SessionKind::Web {profile: old_profile,on_host: old_host,binding_generation: old_generation,..},
                SessionKind::Web {profile,on_host,binding_generation,..}) = (&before.kind,&mut s.kind) {
            // One actual owning mutation, including legacy Native commands and
            // archive A→B→A. URL/title updates keep the same runtime binding.
            let source_changed=old_profile!=profile || old_host!=on_host || before.archived!=s.archived;
            *binding_generation=if source_changed {old_generation.saturating_add(1)} else {*old_generation};
        }
        if let (SessionKind::Web {metadata_revision:old_revision,..},SessionKind::Web {metadata_revision,..})=(&before.kind,&mut s.kind) {
            let forced=*metadata_revision>*old_revision;
            *metadata_revision=*old_revision;
            let metadata_changed=before.kind!=s.kind || before.content_title!=s.content_title || before.archived!=s.archived;
            if let SessionKind::Web {metadata_revision,..}=&mut s.kind {
                *metadata_revision=if forced||metadata_changed {old_revision.saturating_add(1)} else {*old_revision};
            }
        }
        //
        let stopped = matches!(before.state, SessionState::Busy { .. }) && !matches!(s.state, SessionState::Busy { .. });
        if s.archived || matches!(s.state, SessionState::Exited { .. }) {
            texo_proto::program_status::retain_results(&mut s.program_records);
        }
        if s.archived || matches!(s.state, SessionState::Exited { .. }) || stopped {
            s.progress = None;
        }
        if *s == before {
            return Update::Unchanged;
        }
        let touched_changed = s.touched != before.touched || s.touched_after != before.touched_after
            || s.touched_thread != before.touched_thread || s.agent != before.agent
            || s.kind != before.kind || s.foreground != before.foreground || s.archived != before.archived;
        let changed = s.clone();
        self.mark(id);
        if touched_changed { self.touch_event(id); }
        Update::Changed(Box::new(changed))
    }

    ///
    pub fn set_progress(&mut self, id: &SessionId, progress: Option<TerminalProgress>) -> Update {
        let Some(s) = self.sessions.iter_mut().find(|s| s.id == *id) else {
            return Update::Missing;
        };
        let progress = if s.archived || matches!(s.state, SessionState::Exited { .. }) { None } else { progress };
        if s.progress == progress {
            return Update::Unchanged;
        }
        s.progress = progress;
        Update::Changed(Box::new(s.clone()))
    }

    ///
    ///
    pub fn reconcile(&mut self, is_live: impl Fn(&Path) -> bool) -> Vec<SessionId> {
        let mut changed = Vec::new();
        for s in &mut self.sessions {
            let Liveness::Hosted { socket, .. } = &s.liveness else {
                continue;
            };
            if is_live(socket) {
                continue;
            }
            s.liveness = Liveness::Restorable;
            texo_proto::program_status::retain_results(&mut s.program_records);
            s.state = SessionState::Exited { code: -1 };
            s.progress = None;
            changed.push(s.id.clone());
        }
        for id in &changed {
            self.mark(id);
        }
        changed
    }

    /// Publish a single candidate only after session rows and the original
    /// operation receipt commit in ONE database transaction. Caller holds the
    /// broker saving gate and workspace mutex; failed IO leaves memory unchanged.
    pub fn commit_operation(&mut self, path:&Path, id:&SessionId, after:Option<Session>, request:&str, receipt:&[u8]) -> Result<()> {
        let batch=self.pending()?;
        let before=self.sessions.iter().find(|s|s.id==*id).cloned();
        let known=after.as_ref().map(persisted).transpose()?;
        let mut committed_raw=None;
        let mut db=open_store(path)?;
        db.transaction(|tx| {
            batch.write(tx)?;
            if let Some(known)=&known {
                let raw=texo_storage::get(tx,"sessions",id.as_str())?.map(|b|serde_json::from_slice::<serde_json::Value>(&b)).transpose()?;
                let raw=match (raw,before.as_ref()) {
                    (Some(raw),Some(before))=>texo_storage::preserve_fields(&raw,&persisted(before)?,known),
                    _=>known.clone(),
                };
                texo_storage::put_preserving_order(tx,"sessions",id.as_str(),&serde_json::to_vec(&raw)?)?;
                committed_raw=Some(raw);
            } else if before.is_some() {texo_storage::remove(tx,"sessions",id.as_str())?;}
            let known:serde_json::Value=serde_json::from_slice(receipt)?;
            let value=if let Some(old)=texo_storage::get(tx,"session_operations",request)? {
                let raw:serde_json::Value=serde_json::from_slice(&old)?;
                let decoded:texo_proto::lifecycle::Receipt=serde_json::from_value(raw.clone())?;
                texo_storage::preserve_fields(&raw,&serde_json::to_value(decoded)?,&known)
            } else {known};
            texo_storage::put(tx,"session_operations",request,&serde_json::to_vec(&value)?,0)?;
            let operation:texo_proto::lifecycle::Receipt=serde_json::from_value(value)?;
            let index=format!("{}:{}",operation.intent.session,operation.intent.expected_created);
            let mut pending:Vec<String>=texo_storage::get(tx,"pending_session_operations",&index)?.map(|b|serde_json::from_slice(&b)).transpose()?.unwrap_or_default();
            pending.retain(|id|id!=request);
            if operation.status==texo_proto::lifecycle::Status::Accepted{pending.push(request.into());}
            if pending.is_empty(){texo_storage::remove(tx,"pending_session_operations",&index)}else{texo_storage::put(tx,"pending_session_operations",&index,&serde_json::to_vec(&pending)?,0)}
        })?;
        self.committed(batch);
        if let Some(after)=after {
            if let Some(current)=self.sessions.iter_mut().find(|s|s.id==*id){*current=after;}else{self.sessions.push(after);}
            self.remember_original(id.to_string(), committed_raw.unwrap(), known.unwrap());
        } else {self.sessions.retain(|s|s.id!=*id);self.originals.remove(id.as_str());}
        self.dirty.remove(id.as_str());
        Ok(())
    }

    pub fn default_title(kind: &SessionKind) -> String {
        match kind {
            SessionKind::Terminal { command, .. } => command
                .first()
                .map(|c| {
                    Path::new(c)
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_else(|| c.clone())
                })
                .unwrap_or_else(|| "shell".into()),
            SessionKind::Web { url, .. } => url.clone(),
            SessionKind::File { path } => path
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_else(|| path.display().to_string()),
            SessionKind::Page { page } => page.clone(),
            SessionKind::AgentStream { command, .. } => command
                .first()
                .map(|c| {
                    Path::new(c)
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                        .unwrap_or_else(|| c.clone())
                })
                .unwrap_or_else(|| "agent".into()),
        }
    }
}

pub struct Batch {
    rows: Vec<(String, u64, Option<(serde_json::Value, serde_json::Value)>)>,
}
impl Batch {
    pub fn persist(&self, path: &Path) -> Result<()> {
        let mut db = open_store(path)?;
        db.transaction(|tx| self.write(tx))
    }
    fn write(&self, tx:&texo_storage::rusqlite::Transaction<'_>)->Result<()> {
        for (id,_,value) in &self.rows {
            if let Some((raw,_))=value {texo_storage::put_preserving_order(tx,"sessions",id,&serde_json::to_vec(raw)?)?;}
            else {texo_storage::remove(tx,"sessions",id)?;}
        }
        Ok(())
    }
}

pub(crate) fn open_store(path: &Path) -> Result<texo_storage::Store> {
    let mut db = texo_storage::Store::open(&texo_storage::database_path(path), "sessions")?;
    db.transaction(|tx| {
        if texo_storage::meta(tx, "imported")?.is_some() {
            return Ok(());
        }
        let mut root = match std::fs::read(path) {
            Ok(bytes) => serde_json::from_slice::<serde_json::Value>(&bytes)
                .context("invalid legacy session ledger; original preserved")?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => serde_json::json!({}),
            Err(e) => return Err(e.into()),
        };
        let object = root
            .as_object_mut()
            .context("invalid legacy session ledger")?;
        let mut keys = std::collections::BTreeSet::new();
        let mut ordinal = 0;
        for collection in ["sessions", "retained"] {
            if let Some(values) = object.remove(collection) {
                for value in values.as_array().context("invalid legacy session array")? {
                    let id = value
                        .get("id")
                        .and_then(|v| v.as_str())
                        .map(str::to_owned)
                        .unwrap_or_else(|| format!("#retained:{ordinal}"));
                    anyhow::ensure!(keys.insert(id.clone()), "duplicate legacy session ID {id}");
                    texo_storage::put(tx, "sessions", &id, &serde_json::to_vec(value)?, ordinal)?;
                    ordinal += 1;
                }
            }
        }
        texo_storage::set_meta(tx, "legacy-root", &serde_json::to_vec(&root)?)?;
        texo_storage::set_meta(tx, "imported", b"1")
    })?;
    Ok(db)
}

pub fn socket_is_live(path: &Path) -> bool {
    std::os::unix::net::UnixStream::connect(path).is_ok()
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;

    fn find<'a>(ws: &'a Workspace, id: &str) -> &'a Session {
        let id = SessionId::from_raw(id);
        ws.sessions()
            .iter()
            .find(|s| s.id == id)
            .expect("会话不在册")
    }

    fn terminal(cwd: &str) -> SessionKind {
        SessionKind::Terminal {
            command: vec!["/usr/bin/claude".into()],
            cwd: PathBuf::from(cwd),
            env: vec![],
            login: false,
            tmux: false,
        }
    }

    fn session(id: &str, liveness: Liveness) -> Session {
        Session {
            creation: None,
            id: SessionId::from_raw(id),
            kind: terminal("/tmp"),
            title: "claude".into(),
            archived: false,
            foreground: None,
            shell_commands: Vec::new(),
            program_records: vec![],
            terminal_reports: false,
            renamed: false,
            content_title: None,
            task: None,
            state: SessionState::Idle,
            liveness,
            created_at: 0,
            snapshot: None,
            parent: None,
            agent: None,
            host_build: None,
            touched: Vec::new(),
            touched_thread: None,
            touched_after: None,
            handoff: None,
            progress: None,
        }
    }

    #[test]
    fn loading_preserves_files_until_journal_recovery_is_available() {
        let mut legacy = session("codex1", Liveness::Restorable);
        legacy.kind = SessionKind::AgentStream {
            command: vec!["texo".into(), "codex-app".into()],
            cwd: "/repo".into(),
            env: vec![],
            login: false,
        };
        legacy.agent = Some(texo_proto::AgentSession {
            tool: texo_proto::AgentTool::Codex,
            id: "thread-1".into(),
            cwd: "/repo".into(),
        });
        legacy.touched = vec!["/repo/another-session.rs".into()];
        let mut verified = legacy.clone();
        verified.id = SessionId::from_raw("codex2");
        verified.touched_thread = Some("thread-1".into());
        verified.touched = vec!["/repo/own.rs".into()];
        let mut terminal = legacy.clone();
        terminal.id = SessionId::from_raw("tui123");
        terminal.kind = self::terminal("/repo");
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("state.json");
        let mut ws = Workspace::default();
        for s in [legacy, verified, terminal] {
            ws.insert_session(s);
        }
        std::fs::write(&path, ws.snapshot_json().unwrap()).unwrap();
        let restored = Workspace::load(&path).unwrap();
        assert_eq!(
            find(&restored, "codex1").touched,
            ["/repo/another-session.rs"]
        );
        assert_eq!(find(&restored, "codex2").touched, ["/repo/own.rs"]);
        assert_eq!(
            find(&restored, "tui123").touched,
            ["/repo/another-session.rs"]
        );
        assert_eq!(restored.sessions().len(), 3);
    }

    #[test]
    fn an_update_that_changes_nothing_reports_itself_as_unchanged() {
        let mut ws = Workspace::default();
        ws.insert_session(session("a3f9k2", Liveness::Restorable));

        let same = ws.update_session(&SessionId::from_raw("a3f9k2"), |s| {
            s.content_title = None; // Already None
        });
        assert!(matches!(same, Update::Unchanged));

        let real = ws.update_session(&SessionId::from_raw("a3f9k2"), |s| {
            s.content_title = Some("Claude Code".into());
        });
        assert!(matches!(real, Update::Changed(_)));

        let again = ws.update_session(&SessionId::from_raw("a3f9k2"), |s| {
            s.content_title = Some("Claude Code".into());
        });
        assert!(matches!(again, Update::Unchanged));
    }

    #[test]
    fn updating_a_session_that_is_gone_is_distinguishable_from_a_no_op() {
        let mut ws = Workspace::default();
        let missing = ws.update_session(&SessionId::from_raw("nobody"), |s| s.title = "x".into());
        assert!(matches!(missing, Update::Missing));
    }

    #[test]
    fn reconcile_marks_dead_hosts_but_keeps_their_records() {
        let mut ws = Workspace::default();
        ws.insert_session(session(
            "aaaaaa",
            Liveness::Hosted {
                socket: PathBuf::from("/tmp/alive.sock"),
                pid: 1,
                admission:None,
            },
        ));
        ws.insert_session(session(
            "bbbbbb",
            Liveness::Hosted {
                socket: PathBuf::from("/tmp/dead.sock"),
                pid: 2,
                admission:None,
            },
        ));

        let changed = ws.reconcile(|p| p.ends_with("alive.sock"));

        assert_eq!(changed.len(), 1);
        assert_eq!(
            ws.sessions().len(),
            2,
            "死掉的记录不该被删 —— 还要能原地重开"
        );
        let dead = find(&ws, "bbbbbb");
        assert_eq!(dead.state, SessionState::Exited { code: -1 });
        assert_eq!(dead.liveness, Liveness::Restorable);
    }

    #[test]
    fn reconcile_leaves_sessions_we_never_hosted_alone() {
        let mut ws = Workspace::default();
        let mut web = session("aaaaaa", Liveness::Restorable);
        web.kind = SessionKind::Web {
            url: "http://localhost:3000".into(),
            profile: None,
            on_host: false,
            binding_generation: 0, metadata_revision:0,
        };
        ws.insert_session(web);

        assert!(ws.reconcile(|_| false).is_empty());
        assert_eq!(find(&ws, "aaaaaa").state, SessionState::Idle);
    }

    fn half() -> Option<TerminalProgress> {
        Some(TerminalProgress { state: texo_proto::model::ProgressState::Normal, percent: Some(50) })
    }

    #[test]
    fn progress_is_broadcast_material_not_a_disk_write() {
        let mut ws = Workspace::default();
        ws.insert_session(session("aaaaaa", Liveness::Restorable));
        let _ = ws.pending().map(|batch| ws.committed(batch));
        let id = SessionId::from_raw("aaaaaa");
        assert!(matches!(ws.set_progress(&id, half()), Update::Changed(s) if s.progress == half()));
        assert!(ws.pending().unwrap().rows.is_empty(), "进度变化不该记脏");
        assert!(matches!(ws.set_progress(&id, half()), Update::Unchanged));
        assert!(matches!(ws.set_progress(&SessionId::from_raw("gone00"), None), Update::Missing));
    }

    #[test]
    fn progress_never_reaches_the_ledger_even_when_the_row_is_saved() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("state.json");
        let mut ws = Workspace::default();
        ws.insert_session(session("aaaaaa", Liveness::Restorable));
        let id = SessionId::from_raw("aaaaaa");
        let _ = ws.set_progress(&id, half());
        let _ = ws.update_session(&id, |s| s.title = "cargo build".into());
        let batch = ws.pending().unwrap();
        batch.persist(&path).unwrap();
        ws.committed(batch);
        assert!(ws.originals.is_empty(), "剥掉进度后的那份仍是规范行");
        let db = open_store(&path).unwrap();
        let bytes = texo_storage::get(db.connection(), "sessions", "aaaaaa").unwrap().unwrap();
        let row: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert!(row.get("progress").is_none(), "{row}");
        assert_eq!(row["title"], "cargo build");
        let loaded = Workspace::load(&path).unwrap();
        assert_eq!(find(&loaded, "aaaaaa").progress, None, "重启后不能留着旧进度条");
    }

    #[test]
    fn exited_or_archived_sessions_drop_their_progress() {
        let mut ws = Workspace::default();
        ws.insert_session(session("aaaaaa", Liveness::Restorable));
        ws.insert_session(session("bbbbbb", Liveness::Restorable));
        let (a, b) = (SessionId::from_raw("aaaaaa"), SessionId::from_raw("bbbbbb"));
        let _ = ws.set_progress(&a, half());
        let _ = ws.set_progress(&b, half());
        let _ = ws.update_session(&a, |s| s.state = SessionState::Exited { code: 0 });
        let _ = ws.update_session(&b, |s| s.archived = true);
        assert_eq!(find(&ws, "aaaaaa").progress, None);
        assert_eq!(find(&ws, "bbbbbb").progress, None);
        assert!(matches!(ws.set_progress(&a, half()), Update::Unchanged), "退出后晚到的上报不收");
        assert!(matches!(ws.set_progress(&b, half()), Update::Unchanged));
    }

    #[test]
    fn a_session_that_stops_running_drops_progress_but_an_idle_shell_keeps_it() {
        let mut ws = Workspace::default();
        ws.insert_session(session("aaaaaa", Liveness::Restorable));
        ws.insert_session(session("bbbbbb", Liveness::Restorable));
        let (agent, shell) = (SessionId::from_raw("aaaaaa"), SessionId::from_raw("bbbbbb"));
        let _ = ws.update_session(&agent, |s| s.state = SessionState::Busy { what: None });
        let _ = ws.set_progress(&agent, half());
        let _ = ws.update_session(&agent, |s| s.state = SessionState::Busy { what: Some("后台".into()) });
        assert_eq!(find(&ws, "aaaaaa").progress, half(), "还在跑，只是换了说法");
        let _ = ws.update_session(&agent, |s| s.state = SessionState::Waiting { why: Some(texo_proto::REVIEW_PENDING_REASON.into()) });
        assert_eq!(find(&ws, "aaaaaa").progress, None, "一轮结束，被打断的脚本留下的进度要收掉");

        let _ = ws.set_progress(&shell, half());
        let _ = ws.update_session(&shell, |s| s.foreground = Some("cargo".into()));
        let _ = ws.update_session(&shell, |s| s.state = SessionState::Idle);
        assert_eq!(find(&ws, "bbbbbb").progress, half());
    }

    #[test]
    fn progress_from_a_newer_peer_that_does_not_parse_is_ignored() {
        let mut value = serde_json::to_value(session("aaaaaa", Liveness::Restorable)).unwrap();
        value["progress"] = serde_json::json!({"state": "sparkling", "percent": 3});
        let back: Session = serde_json::from_value(value).unwrap();
        assert_eq!(back.progress, None);
        let mut value = serde_json::to_value(session("aaaaaa", Liveness::Restorable)).unwrap();
        value["progress"] = serde_json::json!({"state": "paused", "percent": 30});
        let back: Session = serde_json::from_value(value).unwrap();
        assert_eq!(back.progress, Some(TerminalProgress { state: texo_proto::model::ProgressState::Paused, percent: Some(30) }));
    }

    #[test]
    fn state_survives_a_save_load_round_trip() {
        let mut ws = Workspace::default();
        let mut archived = session("aaaaaa", Liveness::Restorable);
        archived.archived = true;
        ws.insert_session(archived);

        let json = ws.snapshot_json().unwrap();
        let back: Workspace = serde_json::from_str(&json).unwrap();

        assert_eq!(back.sessions().len(), 1);
        assert_eq!(back.sessions()[0].title, "claude");
        assert!(back.sessions()[0].archived);
    }

    #[test]
    fn old_state_without_an_archive_field_stays_active() {
        let json = serde_json::to_string(&session("aaaaaa", Liveness::Restorable)).unwrap();
        assert!(!json.contains("archived"), "false 时线格式应该和旧版本一致");
        let back: Session = serde_json::from_str(&json).unwrap();
        assert!(!back.archived);
    }

    #[test]
    fn a_corrupt_state_file_is_preserved_and_rejected() {
        let dir = std::env::temp_dir().join(format!("texo-state-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("state.json");
        std::fs::write(&path, "{ 这不是 JSON").unwrap();

        assert!(Workspace::load(&path).is_err());
        assert_eq!(std::fs::read_to_string(&path).unwrap(), "{ 这不是 JSON");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_session_from_a_newer_version_is_retained_instead_of_wiping_the_ledger() {
        let dir = std::env::temp_dir().join(format!("texo-state-retain-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("state.json");

        let known = serde_json::to_value(session("aaaaaa", Liveness::Restorable)).unwrap();
        let alien = serde_json::json!({
            "id": "zzzzzz", "kind": "agent", "adapter": "deepseek",
            "title": "来自未来的会话", "state": "idle", "liveness": "restorable",
            "created_at": 0
        });
        std::fs::write(
            &path,
            serde_json::json!({ "sessions": [known, alien] }).to_string(),
        )
        .unwrap();

        let ws = Workspace::load(&path).unwrap();

        assert_eq!(ws.sessions().len(), 1, "认识的那条要照常上列表");
        assert!(
            !path.with_extension("json.corrupt").exists(),
            "文件不该被判死刑"
        );

        let json = ws.snapshot_json().unwrap();
        let back: serde_json::Value = serde_json::from_str(&json).unwrap();
        assert_eq!(back["retained"][0]["id"], "zzzzzz", "{json}");
        assert_eq!(back["retained"][0]["adapter"], "deepseek", "{json}");

        let repaired = serde_json::json!({
            "sessions": [],
            "retained": [serde_json::to_value(session("zzzzzz", Liveness::Restorable)).unwrap()]
        });
        std::fs::remove_file(texo_storage::database_path(&path)).unwrap();
        std::fs::remove_file(path.with_extension("sqlite3.migrated")).unwrap();
        std::fs::write(&path, repaired.to_string()).unwrap();
        let ws = Workspace::load(&path).unwrap();
        assert_eq!(ws.sessions().len(), 1, "解得出来的不该一直躺在 retained 里");
        assert!(!ws.snapshot_json().unwrap().contains("retained"));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_unknown_agent_tool_no_longer_disqualifies_the_whole_session() {
        let mut value = serde_json::to_value(session("aaaaaa", Liveness::Restorable)).unwrap();
        value["agent"] = serde_json::json!({
            "tool": "deepseek", "id": "abc-123", "cwd": "/tmp"
        });
        let s: Session = serde_json::from_value(value).unwrap();
        assert_eq!(s.agent.as_ref().unwrap().tool.as_str(), "deepseek");
    }

    #[test]
    fn a_missing_state_file_is_just_a_fresh_workspace() {
        let ws = Workspace::load(Path::new("/tmp/texo-definitely-not-here-8x7y6z.json")).unwrap();
        assert_eq!(ws.sessions().len(), 0);
    }

    #[test]
    fn canonical_inventory_does_not_keep_duplicate_json_snapshots() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("state.json");
        let mut ws = Workspace::default();
        // Match the observed local inventory size without reading user data.
        for n in 0..2226 {
            let mut row = session(&format!("s{n:05}"), Liveness::Restorable);
            row.archived = n < 2105;
            if let SessionKind::Terminal { env, .. } = &mut row.kind {
                env.push(("FIXTURE_CONTEXT".into(), "x".repeat(2048)));
            }
            ws.insert_session(row);
        }
        let batch = ws.pending().unwrap();
        let duplicate_json_bytes: usize = batch.rows.iter().filter_map(|(_, _, value)| value.as_ref())
            .map(|(raw, known)| serde_json::to_vec(raw).unwrap().len() + serde_json::to_vec(known).unwrap().len()).sum();
        batch.persist(&path).unwrap();
        ws.committed(batch);
        assert!(ws.originals.is_empty(), "committed canonical rows need no preservation copies");
        drop(ws);
        let mut ws = Workspace::load(&path).unwrap();
        assert_eq!(ws.sessions.len(), 2226);
        assert_eq!(ws.sessions.iter().filter(|s| s.archived).count(), 2105);
        assert!(ws.originals.is_empty(), "loading must not allocate two extra JSON trees per session");
        let id = SessionId::from_raw("s00001");
        let _ = ws.update_session(&id, |s| s.snapshot = Some("temporary snapshot".into()));
        let batch = ws.pending().unwrap();
        batch.persist(&path).unwrap();
        ws.committed(batch);
        let _ = ws.update_session(&id, |s| s.snapshot = None);
        let batch = ws.pending().unwrap();
        batch.persist(&path).unwrap();
        ws.committed(batch);
        assert!(ws.originals.is_empty());
        let loaded = Workspace::load(&path).unwrap();
        assert!(find(&loaded, id.as_str()).snapshot.is_none(), "cleared optional fields must stay removed");
        println!("inventory: 2226 canonical rows; duplicate serialized JSON payload bytes avoided: {duplicate_json_bytes}");
    }

    #[test]
    fn noncanonical_nested_fields_survive_updates_and_optional_field_removal() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("state.json");
        let mut original = session("future", Liveness::Restorable);
        original.agent = Some(texo_proto::AgentSession { tool:texo_proto::AgentTool::Codex, id:"thread".into(), cwd:"/repo".into() });
        let mut raw = serde_json::to_value(original).unwrap();
        raw["future"] = serde_json::json!({"keep":true});
        raw["agent"]["future"] = serde_json::json!({"nested":[1, 2, 3]});
        raw["snapshot"] = serde_json::json!([1, 2, 3]);
        std::fs::write(&path, serde_json::json!({"sessions":[raw]}).to_string()).unwrap();
        let mut ws = Workspace::load(&path).unwrap();
        assert_eq!(ws.originals.len(), 1);
        let _ = ws.update_session(&SessionId::from_raw("future"), |s| { s.snapshot = None; s.title = "updated".into(); });
        let batch = ws.pending().unwrap();
        batch.persist(&path).unwrap();
        ws.committed(batch);
        assert_eq!(ws.originals.len(), 1);
        let db = open_store(&path).unwrap();
        let stored = texo_storage::get(db.connection(), "sessions", "future").unwrap().unwrap();
        let row: serde_json::Value = serde_json::from_slice(&stored).unwrap();
        assert_eq!(row["future"]["keep"], true);
        assert_eq!(row["agent"]["future"]["nested"], serde_json::json!([1, 2, 3]));
        assert!(row.get("snapshot").is_none());
        assert_eq!(row["title"], "updated");
        let reloaded = Workspace::load(&path).unwrap();
        assert_eq!(reloaded.originals.len(), 1);
        assert_eq!(find(&reloaded, "future").title, "updated");
    }

    #[test]
    fn incremental_commit_keeps_newer_changes_and_unknown_fields() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("state.json");
        let mut value = serde_json::to_value(session("one", Liveness::Restorable)).unwrap();
        value["future-extension"] = serde_json::json!({"keep":true});
        let legacy = serde_json::json!({"sessions":[value],"root-extension":7}).to_string();
        std::fs::write(&path, &legacy).unwrap();
        let mut ws = Workspace::load(&path).unwrap();
        let id = SessionId::from_raw("one");
        let _ = ws.update_session(&id, |s| s.title = "first".into());
        let batch = ws.pending().unwrap();
        let _ = ws.update_session(&id, |s| s.title = "second".into());
        batch.persist(&path).unwrap();
        ws.committed(batch);
        assert_eq!(Workspace::load(&path).unwrap().sessions()[0].title, "first");
        let batch = ws.pending().unwrap();
        assert_eq!(batch.rows.len(), 1);
        batch.persist(&path).unwrap();
        ws.committed(batch);
        assert!(ws.pending().unwrap().rows.is_empty());
        let db = open_store(&path).unwrap();
        let bytes = texo_storage::get(db.connection(), "sessions", "one")
            .unwrap()
            .unwrap();
        let row: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(row["future-extension"]["keep"], true);
        assert_eq!(row["title"], "second");
        assert_eq!(std::fs::read_to_string(&path).unwrap(), legacy);
        ws.remove_session(&id);
        let batch = ws.pending().unwrap();
        batch.persist(&path).unwrap();
        assert!(Workspace::load(&path).unwrap().sessions().is_empty());
        std::fs::write(texo_storage::database_path(&path), b"corrupt database").unwrap();
        assert!(
            Workspace::load(&path).is_err(),
            "never reopen stale legacy JSON"
        );
    }

    #[test]
    fn titles_come_from_the_command_basename() {
        assert_eq!(Workspace::default_title(&terminal("/tmp")), "claude");
        assert_eq!(
            Workspace::default_title(&SessionKind::Terminal {
                command: vec![],
                cwd: PathBuf::from("/tmp"),
                env: vec![],
                login: false,
                tmux: false,
            }),
            "shell"
        );
    }
}
