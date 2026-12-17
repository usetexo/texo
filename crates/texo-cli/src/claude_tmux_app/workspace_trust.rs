//! Explicit pre-launch consent, rendered by the client as a native trust card.
//! Home consent applies only to the original process, without opening a terminal.
use super::*;
use std::io::Write;
use std::os::unix::fs::MetadataExt;

pub(super) const NAME: &str = "workspace_trust";
const REQUEST_ID_PREFIX: &str = "workspace-trust-";
pub(super) const EXPLANATION: &str = "After trusting, Claude can load this directory's project settings, hooks and MCP configuration, and read/write files or run commands under the existing permission rules. Only trust projects whose source you know.";

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Request {
    pub id: String,
    pub path: PathBuf,
    device: u64,
    inode: u64,
    #[serde(default)]
    pub(super) terminal_started: bool,
    #[serde(default)]
    confirmation: Option<HomeConfirmation>,
    #[serde(default)]
    consent_version: u8,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct HomeConfirmation {
    generation: String,
    pane: Option<String>,
    moved: bool,
    submitted: bool,
    deadline: u64,
    #[serde(default)]
    dialog: Option<String>,
    #[serde(default)]
    dialog_ready_at_ms: u64,
}

fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs()
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64
}

fn is_home_path(path: &Path) -> bool {
    std::env::var_os("HOME").and_then(|home| PathBuf::from(home).canonicalize().ok()).as_deref()==Some(path)
}

/// Recognize only the live two-choice workspace dialog for this exact path.
fn home_dialog(screen: &str, path: &Path) -> Option<&'static str> {
    let rows: Vec<_> = screen.lines().map(str::trim).filter(|r| !r.is_empty()).collect();
    let header = rows.iter().position(|r| *r == "Accessing workspace:")?;
    if rows[..header].iter().any(|r| !r.chars().all(|c| matches!(c, '─' | '━' | '═' | '-'))) {
        return None;
    }
    if rows.get(header + 1).copied()? != path.to_str()? { return None; }
    if !screen.contains("Claude Code'll be able to read, edit, and execute files here.")
        || !screen.contains("Enter to confirm") || !screen.contains("Esc to cancel") { return None; }
    let mut options = Vec::new();
    let mut selected = None;
    for row in rows {
        let focused = row.starts_with(['❯', '›', '>']);
        let text = row.trim_start_matches(['❯', '›', '>']).trim();
        if matches!(text, "No, exit" | "Yes, I trust this folder") {
            options.push(text);
            if focused && selected.replace(options.len()-1).is_some() { return None; }
        }
    }
    if options.len() != 2 || !options.contains(&"No, exit") || !options.contains(&"Yes, I trust this folder") { return None; }
    let yes=options.iter().position(|r| *r=="Yes, I trust this folder")?;
    let selected=selected?;
    Some(if selected==yes {"Enter"} else if selected<yes {"Down"} else {"Up"})
}

impl Request {
    pub(super) fn process_exited(&mut self) {
        self.terminal_started=false;
        self.confirmation=None;
    }
    fn is_home(&self) -> bool {
        is_home_path(&self.path)
    }

    fn validate(&self) -> Result<()> {
        let metadata = std::fs::metadata(&self.path).context("Directory no longer exists; select it again")?;
        if !metadata.is_dir() || metadata.dev() != self.device || metadata.ino() != self.inode {
            bail!("Directory changed; reopen the session before confirming");
        }
        Ok(())
    }

    pub fn new(path: &Path) -> Result<Self> {
        let path = path.canonicalize()?;
        let metadata = std::fs::metadata(&path)?;
        if !metadata.is_dir() {
            bail!("Select a project directory");
        }
        Ok(Self {
            id: format!("{REQUEST_ID_PREFIX}{}", uuid()),
            path,
            device: metadata.dev(),
            inode: metadata.ino(),
            terminal_started: false,
            confirmation: None,
            consent_version: 1,
        })
    }

    pub fn event(&self) -> Value {
        let scope = if self.is_home() {"\n\nThis trust applies only to the current Claude process."} else {""};
        json!({"approval_id":self.id,"name":NAME,"workspace_path":self.path,
            "summary":format!("{}\n\n{EXPLANATION}{scope}", self.path.display()),
            "allowed_decisions":["allow_once","deny"], "requires_terminal":self.is_home() && self.consent_version==0,
            "consent_version":self.consent_version,
            "trust_scope":if self.is_home() {"process"} else {"directory"}})
    }
}

pub(super) fn config_path() -> PathBuf {
    let config = crate::claude_costs::config_dir();
    if std::env::var_os("CLAUDE_CONFIG_DIR").is_some() {
        config.join(".claude.json")
    } else {
        config.parent().unwrap_or(&config).join(".claude.json")
    }
}

fn read(path: &Path) -> Result<Option<Vec<u8>>> {
    match std::fs::read(path) {
        Ok(bytes) if bytes.len() <= 16 * 1024 * 1024 => Ok(Some(bytes)),
        Ok(_) => bail!("Claude configuration is too large; left unchanged"),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn parse(bytes: Option<&[u8]>) -> Result<Value> {
    let value = match bytes {
        Some(bytes) => serde_json::from_slice(bytes).context("Cannot read Claude configuration; left unchanged")?,
        None => json!({}),
    };
    if !value.is_object() || value.get("projects").is_some_and(|p| !p.is_object()) {
        bail!("Invalid Claude configuration structure; left unchanged");
    }
    Ok(value)
}

pub(super) fn accepted(config: &Path, cwd: &Path) -> Result<bool> {
    let cwd = cwd.canonicalize()?;
    // Claude ignores a persisted home trust bit. Every new home process needs
    // a fresh explicit decision, including configurations left by older clients.
    if is_home_path(&cwd) { return Ok(false); }
    let bytes = read(config)?;
    let value = parse(bytes.as_deref())?;
    Ok(value["projects"][cwd.to_string_lossy().as_ref()]["hasTrustDialogAccepted"] == true)
}

struct ConfigLocks(Vec<PathBuf>);
impl Drop for ConfigLocks {
    fn drop(&mut self) {
        for path in self.0.iter().rev() {
            let _ = std::fs::remove_dir(path);
        }
    }
}

pub(super) fn accept(config: &Path, request: &Request) -> Result<()> {
    request.validate()?;
    // Claude deliberately does not persist trust for the home directory.
    if request.is_home() {
        bail!("Select a specific project directory; Claude home-directory trust requires one-time confirmation in its TUI");
    }
    let parent = config.parent().context("Invalid Claude configuration path")?;
    std::fs::create_dir_all(parent)?;
    let lexical = parent
        .canonicalize()?
        .join(config.file_name().context("Invalid Claude configuration path")?);
    let target = match lexical.canonicalize() {
        Ok(path) => path,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
            if lexical
                .symlink_metadata()
                .is_ok_and(|m| m.file_type().is_symlink())
            {
                bail!("Claude configuration link target does not exist; left unchanged");
            }
            lexical.clone()
        }
        Err(error) => return Err(error.into()),
    };
    let mut paths = vec![lexical, target.clone()];
    paths.sort();
    paths.dedup();
    let mut locks = ConfigLocks(Vec::new());
    for path in paths {
        // Same atomic mkdir lock used by native Claude config writers. Never
        // take over an existing lock based only on its age or a missing PID.
        let lock = PathBuf::from(format!("{}.lock", path.display()));
        std::fs::create_dir(&lock).context("Claude is saving configuration; click Trust again later")?;
        locks.0.push(lock);
    }
    let before = read(&target)?;
    let mut value = parse(before.as_deref())?;
    let key = request.path.to_string_lossy();
    if value["projects"].is_null() {
        value["projects"] = json!({});
    }
    if value["projects"][key.as_ref()].is_null() {
        value["projects"][key.as_ref()] = json!({});
    }
    if !value["projects"][key.as_ref()].is_object() {
        bail!("Invalid Claude project configuration structure; left unchanged");
    }
    value["projects"][key.as_ref()]["hasTrustDialogAccepted"] = json!(true);
    let mut temp = tempfile::NamedTempFile::new_in(target.parent().unwrap())?;
    let permissions = std::fs::metadata(&target)
        .map(|m| m.permissions())
        .unwrap_or_else(|_| std::fs::Permissions::from_mode(0o600));
    temp.as_file().set_permissions(permissions)?;
    temp.write_all(&serde_json::to_vec_pretty(&value)?)?;
    temp.as_file().sync_all()?;
    if read(&target)? != before {
        bail!("Claude configuration was just updated by another process; not overwritten; click Trust again");
    }
    temp.persist(&target).map_err(|error| error.error)?;
    Ok(())
}

impl Bridge {
    pub(super) async fn show_workspace_trust(&mut self) -> Result<()> {
        if let Some(request)=self.record.workspace_trust.as_mut().filter(|r|r.is_home() && r.consent_version==0) {
            // The old ID authorized opening a terminal, not granting trust.
            // Rotate it before advertising the new decision to any client.
            request.id=format!("{REQUEST_ID_PREFIX}{}",uuid());
            request.consent_version=1;
            request.confirmation=None;
            self.shown=None;
            self.save()?;
        }
        let Some(request) = self.record.workspace_trust.clone() else {
            return Ok(());
        };
        if self.shown.as_deref() != Some(&request.id) {
            self.emit(None, "approval_required", request.event())
                .await?;
            self.shown = Some(request.id);
        }
        Ok(())
    }

    pub(super) async fn decide_workspace_trust(
        &mut self,
        id: &str,
        decision: ApprovalDecision,
    ) -> Result<bool> {
        let Some(mut request) = self.record.workspace_trust.clone().filter(|r| r.id == id) else {
            // This namespace is reserved by this module. A retired trust card
            // is an acknowledged no-op, never a current tool permission/error.
            return Ok(id.starts_with(REQUEST_ID_PREFIX));
        };
        if decision == ApprovalDecision::AllowSession {
            bail!("Directory trust does not support bulk or session-wide authorization");
        }
        if request.is_home() && request.consent_version==0 && decision==ApprovalDecision::AllowOnce {
            self.show_workspace_trust().await?;
            return Ok(true);
        }
        let home_consent = decision == ApprovalDecision::AllowOnce && request.is_home();
        if home_consent {
            request.validate()?;
            if request.confirmation.is_some() { return Ok(true); }
            self.record.workspace_trust = None;
            if let Err(error) = self.start_with_home_terminal(true).await {
                self.record.workspace_trust = Some(request);
                self.save()?;
                return Err(error);
            }
            request.terminal_started = true;
            request.confirmation = Some(HomeConfirmation { generation:self.record.generation.clone(),
                pane:None, moved:false, submitted:false, deadline:now()+30, dialog:None, dialog_ready_at_ms:0 });
            self.record.workspace_trust = Some(request);
            self.save()?;
            // The explicit native decision grants only this process. Keep the
            // approval and task until its verified private SessionStart arrives.
            return Ok(true);
        }
        if decision == ApprovalDecision::AllowOnce {
            accept(&self.trust_config, &request)?;
            self.record.workspace_trust = None;
            if let Err(error) = self.start().await {
                self.record.workspace_trust = Some(request);
                self.save()?;
                return Err(error);
            }
            if self.record.workspace_trust.is_none() {
                if let Some(prompt) = self.record.startup_prompt.take() {
                    self.queue.push_back((prompt, vec![], vec![], None, None));
                }
            }
        } else {
            if request.terminal_started { self.pane.kill().await?; }
            self.record.workspace_trust = None;
            self.record.startup_cancelled = true;
        }
        self.save()?;
        self.shown = None;
        self.emit(
            None,
            "approval_resolved",
            json!({"approval_id":id,"name":NAME,"decision":decision.label()}),
        )
        .await?;
        Ok(true)
    }

    pub(super) async fn advance_home_trust(&mut self) -> Result<()> {
        let Some(request) = self.record.workspace_trust.clone().filter(|r| r.is_home() && r.terminal_started && r.consent_version==1) else { return Ok(()); };
        let Some(mut confirmation) = request.confirmation.clone() else { return Ok(()); };
        let step = async {
            request.validate()?;
            if confirmation.generation != self.record.generation { bail!("Claude process changed; confirm the directory again"); }
            if confirmation.deadline > 0 && now() > confirmation.deadline {
                bail!(if confirmation.submitted {"Directory confirmation has not returned; checking the original process"} else {"Claude has not displayed a confirmable directory prompt; try again"});
            }
            if confirmation.submitted { return Ok(()); }
            let identity = self.pane.call(&["display-message","-p","-t","claude",
                "#{pane_id}\t#{pane_pid}\t#{pane_current_path}\t#{pane_dead}"]).await?;
            let parts:Vec<_> = identity.trim_end().split('\t').collect();
            if parts.len()!=4 || !parts[0].starts_with('%') || parts[1].parse::<u32>().ok().filter(|p| *p>0).is_none()
                || parts[3]!="0" || Path::new(parts[2]).canonicalize().ok().as_ref()!=Some(&request.path) {
                bail!("Claude directory or process identity is not ready; try again");
            }
            if confirmation.pane.as_ref().is_some_and(|p| p!=&identity) { bail!("Claude process changed; confirm the directory again"); }
            confirmation.pane=Some(identity.clone());
            self.record.workspace_trust.as_mut().unwrap().confirmation=Some(confirmation.clone());
            self.save()?;
            let screen=self.pane.call(&["capture-pane","-J","-p","-t",parts[0]]).await?;
            let Some(input)=home_dialog(&screen,&request.path) else {
                if confirmation.dialog.take().is_some() {
                    self.record.workspace_trust.as_mut().unwrap().confirmation=Some(confirmation.clone());
                    self.save()?;
                }
                return Ok(());
            };
            // Claude can paint its first prompt before its input listener is
            // ready. Wait for a quiet, unchanged dialog before navigating and
            // again before submitting the observed Yes selection. Never retry
            // an unacknowledged navigation or confirmation key.
            if confirmation.dialog.as_deref()!=Some(&screen) {
                confirmation.dialog=Some(screen);
                confirmation.dialog_ready_at_ms=now_ms()+750;
                self.record.workspace_trust.as_mut().unwrap().confirmation=Some(confirmation.clone());
                self.save()?;
                return Ok(());
            }
            if now_ms()<confirmation.dialog_ready_at_ms { return Ok(()); }
            if self.pane.call(&["display-message","-p","-t","claude",
                "#{pane_id}\t#{pane_pid}\t#{pane_current_path}\t#{pane_dead}"]).await? != identity { bail!("Claude process changed; confirm the directory again"); }
            let key=if input=="Enter" {confirmation.submitted=true;confirmation.deadline=now()+30;input}
                else if !confirmation.moved {confirmation.moved=true;input} else {return Ok(());};
            confirmation.dialog=None;
            self.record.workspace_trust.as_mut().unwrap().confirmation=Some(confirmation.clone());
            // Persist before the input: a lost result cannot replay Enter into
            // a later composer, including after a bridge reconnect.
            self.save()?;
            self.pane.call(&["send-keys","-t",parts[0],key]).await?;
            Ok::<(),anyhow::Error>(())
        }.await;
        if let Err(error)=step {
            if confirmation.submitted {confirmation.deadline=0;}
            self.record.workspace_trust.as_mut().unwrap().confirmation=
                confirmation.submitted.then_some(confirmation);
            self.save()?;
            self.emit(None,"protocol_error",json!({"operation":"workspace_trust","approval_id":request.id,"message":error.to_string()})).await?;
        }
        Ok(())
    }

    pub(super) async fn home_trust_ready(&mut self) -> Result<()> {
        let Some(request) = self.record.workspace_trust.as_ref().filter(|r| r.terminal_started) else { return Ok(()); };
        let id = request.id.clone();
        self.record.workspace_trust = None;
        self.shown = None;
        if let Some(prompt) = self.record.startup_prompt.take() {
            self.queue.push_back((prompt, vec![], vec![], None, None));
        }
        self.save()?;
        self.emit(None, "approval_resolved", json!({"approval_id":id,"name":NAME,"decision":"allow_once"})).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};

    fn fixture() -> (tempfile::TempDir, PathBuf, Request) {
        let root = tempfile::tempdir().unwrap();
        let project = root.path().join("project");
        std::fs::create_dir(&project).unwrap();
        let request = Request::new(&project).unwrap();
        let config = root.path().join(".claude.json");
        (root, config, request)
    }

    #[test]
    fn trust_merges_only_the_confirmed_directory_and_preserves_permissions_and_other_fields() {
        let (_root, config, request) = fixture();
        let original = json!({"keep":{"nested":7},"projects":{"/other":{"hasTrustDialogAccepted":true}},"permissionMode":"manual"});
        write_json(&config, &original).unwrap();
        assert!(!accepted(&config, &request.path).unwrap());
        accept(&config, &request).unwrap();
        let value: Value = serde_json::from_slice(&std::fs::read(&config).unwrap()).unwrap();
        assert_eq!(value["keep"], original["keep"]);
        assert_eq!(value["permissionMode"], "manual");
        assert_eq!(value["projects"]["/other"], original["projects"]["/other"]);
        assert!(accepted(&config, &request.path).unwrap());
        assert!(!PathBuf::from(format!("{}.lock", config.display())).exists());
    }

    #[test]
    fn persisted_home_flag_cannot_replace_current_process_consent() {
        let root=tempfile::tempdir().unwrap();let config=root.path().join(".claude.json");
        let home=PathBuf::from(std::env::var_os("HOME").unwrap()).canonicalize().unwrap();
        let value=json!({"projects":{home.to_string_lossy().as_ref():{"hasTrustDialogAccepted":true}}});
        write_json(&config,&value).unwrap();
        assert!(!accepted(&config,&home).unwrap());
        assert_eq!(serde_json::from_slice::<Value>(&std::fs::read(&config).unwrap()).unwrap(),value);
    }

    #[test]
    fn a_busy_config_lock_is_never_removed_or_written_through() {
        let (_root, config, request) = fixture();
        write_json(&config, &json!({"unrelated":1})).unwrap();
        let lock = PathBuf::from(format!("{}.lock", config.display()));
        std::fs::create_dir(&lock).unwrap();
        let before = std::fs::read(&config).unwrap();
        assert!(accept(&config, &request).is_err());
        assert_eq!(std::fs::read(&config).unwrap(), before);
        assert!(lock.is_dir());
        std::fs::remove_dir(lock).unwrap();
        // Merge a save that finished while the card was displayed.
        write_json(&config, &json!({"unrelated":2})).unwrap();
        accept(&config, &request).unwrap();
        assert_eq!(
            parse(Some(&std::fs::read(config).unwrap())).unwrap()["unrelated"],
            2
        );
    }

    #[test]
    fn corrupt_config_and_replaced_directories_never_gain_trust() {
        let (root, config, request) = fixture();
        for bytes in [b"{broken".as_slice(), b"[]", b"{\"projects\":[]}"] {
            std::fs::write(&config, bytes).unwrap();
            assert!(accept(&config, &request).is_err());
            assert_eq!(std::fs::read(&config).unwrap(), bytes);
        }
        std::fs::remove_file(&config).unwrap();
        std::fs::rename(&request.path, root.path().join("old-project")).unwrap();
        std::fs::create_dir(&request.path).unwrap();
        assert!(accept(&config, &request).is_err());
        assert!(!config.exists());
    }

    #[test]
    fn symlinked_config_keeps_the_link_and_merges_the_real_file() {
        let (root, config, request) = fixture();
        let target = root.path().join("actual-config.json");
        write_json(&target, &json!({"keep":true})).unwrap();
        std::os::unix::fs::symlink(&target, &config).unwrap();
        accept(&config, &request).unwrap();
        assert!(config.symlink_metadata().unwrap().file_type().is_symlink());
        assert_eq!(
            parse(Some(&std::fs::read(&target).unwrap())).unwrap()["keep"],
            true
        );
        assert!(accepted(&target, &request.path).unwrap());
    }

    #[tokio::test]
    async fn native_approval_survives_reconnect_and_cancel_never_launches_claude() {
        let root = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(root.path(), sink.clone()).await;
        bridge.start().await.unwrap();
        let id = bridge.record.workspace_trust.as_ref().unwrap().id.clone();
        bridge.show_workspace_trust().await.unwrap();
        bridge.show_workspace_trust().await.unwrap();
        assert_eq!(
            sink.lock()
                .unwrap()
                .iter()
                .filter(|s| s.contains("approval_required"))
                .count(),
            1
        );
        let record: Record =
            serde_json::from_slice(&std::fs::read(root.path().join(RECORD)).unwrap()).unwrap();
        let mut restored =
            observe::tests::bridge(root.path(), Arc::new(Mutex::new(Vec::new()))).await;
        restored.record = record;
        restored.start().await.unwrap();
        assert_eq!(restored.record.workspace_trust.as_ref().unwrap().id, id);
        assert!(
            !restored
                .decide_workspace_trust("stale", ApprovalDecision::AllowOnce)
                .await
                .unwrap()
        );
        assert!(
            restored
                .decide_workspace_trust(&id, ApprovalDecision::AllowSession)
                .await
                .is_err()
        );
        restored
            .decide_workspace_trust(&id, ApprovalDecision::Deny)
            .await
            .unwrap();
        restored.tick().await.unwrap();
        assert!(restored.record.startup_cancelled);
        assert!(!restored.trust_config.exists());
        assert!(!restored.pane.bin.exists());
    }

    #[tokio::test]
    async fn explicit_trust_starts_once_and_keeps_the_initial_task() {
        let root = tempfile::tempdir().unwrap();
        let mut bridge =
            observe::tests::bridge(root.path(), Arc::new(Mutex::new(Vec::new()))).await;
        let launched = root.path().join("launched");
        std::fs::write(&bridge.pane.bin, format!("#!/bin/sh\ncase \"$5\" in\nhas-session) exit 1 ;;\nnew-session) echo started >> '{}' ;;\nesac\n", launched.display())).unwrap();
        std::fs::set_permissions(&bridge.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        bridge.start().await.unwrap();
        assert!(!launched.exists());
        bridge.record.startup_prompt = Some("keep this task".into());
        let id = bridge.record.workspace_trust.as_ref().unwrap().id.clone();
        bridge
            .decide_workspace_trust(&id, ApprovalDecision::AllowOnce)
            .await
            .unwrap();
        assert_eq!(std::fs::read_to_string(&launched).unwrap(), "started\n");
        assert!(accepted(&bridge.trust_config, &bridge.cwd).unwrap());
        assert_eq!(bridge.queue.front().unwrap().0, "keep this task");
        assert!(
            bridge
                .decide_workspace_trust(&id, ApprovalDecision::AllowOnce)
                .await
                .unwrap()
        );
        assert_eq!(std::fs::read_to_string(launched).unwrap(), "started\n");
        assert_eq!(bridge.queue.len(), 1);
        bridge.input(Input::Approval {approval_id:id,decision:ApprovalDecision::AllowOnce}).await.unwrap();
        assert_eq!(bridge.queue.len(), 1);
    }

    #[tokio::test]
    async fn native_home_consent_keeps_the_task_until_session_start() {
        let root = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(root.path(), sink.clone()).await;
        bridge.cwd = PathBuf::from(std::env::var_os("HOME").unwrap()).canonicalize().unwrap();
        let alive = root.path().join("alive");
        let launches = root.path().join("launches");
        let script = format!("#!/bin/sh\ncase \"$5\" in\nhas-session) test -f {alive} ;;\ndisplay-message) echo 0 ;;\nnew-session) touch {alive}; echo started >> {launches} ;;\nkill-session) rm {alive} ;;\n*) exit 1 ;;\nesac\n",
            alive=texo_proto::sh_quote(&alive.to_string_lossy()), launches=texo_proto::sh_quote(&launches.to_string_lossy()));
        std::fs::write(&bridge.pane.bin, script).unwrap();
        std::fs::set_permissions(&bridge.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        bridge.start().await.unwrap();
        let request = bridge.record.workspace_trust.clone().unwrap();
        assert_eq!(request.event()["requires_terminal"], false);
        assert_eq!(request.event()["trust_scope"], "process");
        assert!(accept(&bridge.trust_config, &request).is_err());
        assert!(!alive.exists() && !bridge.trust_config.exists());
        bridge.record.startup_prompt = Some("original task".into());
        for _ in 0..2 {
            assert!(bridge.decide_workspace_trust(&request.id, ApprovalDecision::AllowOnce).await.unwrap());
        }
        assert_eq!(std::fs::read_to_string(&launches).unwrap(), "started\n");
        assert!(!bridge.trust_config.exists());
        assert!(bridge.queue.is_empty());
        assert_eq!(bridge.record.startup_prompt.as_deref(), Some("original task"));
        assert!(bridge.record.workspace_trust.as_ref().unwrap().terminal_started);
        assert!(bridge.record.workspace_trust.as_ref().unwrap().confirmation.is_some());
        assert!(!sink.lock().unwrap().iter().any(|s| s.contains("workspace_trust_terminal")));
        assert!(!sink.lock().unwrap().iter().any(|s| s.contains("approval_resolved")));

        // A reconnect attaches the same process and retains the same request.
        let saved: Record = serde_json::from_slice(&std::fs::read(root.path().join(RECORD)).unwrap()).unwrap();
        bridge.record = saved;
        bridge.start().await.unwrap();
        assert_eq!(bridge.record.workspace_trust.as_ref().unwrap().id, request.id);
        bridge.observe_lifecycle("ready", &json!({"hook_event_name":"SessionStart"})).await.unwrap();
        assert!(bridge.record.workspace_trust.is_none());
        assert_eq!(bridge.queue.len(), 1);
        assert_eq!(bridge.queue.front().unwrap().0, "original task");
        assert!(!bridge.trust_config.exists());
        bridge.observe_lifecycle("ready-again", &json!({"hook_event_name":"SessionStart"})).await.unwrap();
        assert_eq!(bridge.queue.len(), 1);
        assert_eq!(sink.lock().unwrap().iter().filter(|s| s.contains("approval_resolved")).count(), 1);
        assert!(bridge.decide_workspace_trust(&request.id, ApprovalDecision::AllowOnce).await.unwrap());
        assert_eq!(bridge.queue.len(), 1);
    }

    fn dialog(path:&Path, yes:bool)->String {
        format!("────────────────\nAccessing workspace:\n\n{}\n\nQuick safety check: Is this a project you created or one you trust?\nClaude Code'll be able to read, edit, and execute files here.\nSecurity guide\n{}No, exit\n{}Yes, I trust this folder\nEnter to confirm · Esc to cancel\n",path.display(),if yes {"  "} else {"❯ "},if yes {"❯ "} else {"  "})
    }

    #[test]
    fn home_dialog_requires_exact_live_path_options_and_selection() {
        let path=Path::new("/Users/private");
        let valid=dialog(path,false);
        assert_eq!(home_dialog(&valid,path),Some("Down"));
        assert_eq!(home_dialog(&dialog(path,true),path),Some("Enter"));
        assert_eq!(home_dialog(&valid.replace("❯ No, exit\n  Yes, I trust this folder", "  Yes, I trust this folder\n❯ No, exit"),path),Some("Up"));
        assert_eq!(home_dialog(&valid,Path::new("/another")),None);
        assert_eq!(home_dialog(&format!("old assistant example\n{valid}"),path),None);
        assert_eq!(home_dialog(&valid.replace("No, exit","Another permission"),path),None);
        assert_eq!(home_dialog(&valid.replace("❯ ","  "),path),None);
        assert_eq!(home_dialog(&valid.replace("  Yes, I trust", "❯ Yes, I trust"),path),None);
        assert_eq!(home_dialog("❯ normal composer\nEnter to submit",path),None);
    }

    async fn confirming_bridge(root:&Path,sink:Arc<Mutex<Vec<String>>>)->Bridge {
        let mut bridge=observe::tests::bridge(root,sink).await;
        bridge.cwd=PathBuf::from(std::env::var_os("HOME").unwrap()).canonicalize().unwrap();
        bridge.record.generation="original-generation".into();
        let mut request=Request::new(&bridge.cwd).unwrap();request.terminal_started=true;
        request.confirmation=Some(HomeConfirmation {generation:bridge.record.generation.clone(),pane:None,moved:false,submitted:false,deadline:now()+30,dialog:None,dialog_ready_at_ms:0});
        bridge.record.workspace_trust=Some(request);
        std::fs::write(root.join("identity"),format!("%3\t123\t{}\t0\n",bridge.cwd.display())).unwrap();
        std::fs::write(root.join("screen"),dialog(&bridge.cwd,false)).unwrap();
        let quoted=texo_proto::sh_quote(&root.to_string_lossy());
        std::fs::write(&bridge.pane.bin,format!("#!/bin/sh\ncd {quoted}\ncase \"$5\" in\ndisplay-message) cat identity ;;\ncapture-pane) cat screen ;;\nsend-keys) echo \"$8\" >> keys; if [ -f fail-input ]; then exit 1; fi ;;\n*) exit 1 ;;\nesac\n")).unwrap();
        std::fs::set_permissions(&bridge.pane.bin,std::fs::Permissions::from_mode(0o700)).unwrap();
        bridge
    }

    async fn stable_home_step(bridge:&mut Bridge) {
        bridge.advance_home_trust().await.unwrap();
        bridge.record.workspace_trust.as_mut().unwrap().confirmation.as_mut().unwrap().dialog_ready_at_ms=0;
        bridge.advance_home_trust().await.unwrap();
    }

    #[tokio::test]
    async fn native_home_confirms_only_original_dialog_and_never_replays_enter_after_reconnect() {
        let root=tempfile::tempdir().unwrap();let sink=Arc::new(Mutex::new(Vec::new()));
        let mut bridge=confirming_bridge(root.path(),sink.clone()).await;
        bridge.record.startup_prompt=Some("preserved task".into());
        bridge.advance_home_trust().await.unwrap();
        assert!(!root.path().join("keys").exists());
        stable_home_step(&mut bridge).await;
        assert_eq!(std::fs::read_to_string(root.path().join("keys")).unwrap(),"Down\n");
        assert!(bridge.queue.is_empty());
        for _ in 0..3 {bridge.advance_home_trust().await.unwrap();}
        assert_eq!(std::fs::read_to_string(root.path().join("keys")).unwrap(),"Down\n");
        std::fs::write(root.path().join("screen"),dialog(&bridge.cwd,true)).unwrap();
        bridge.advance_home_trust().await.unwrap();
        assert_eq!(std::fs::read_to_string(root.path().join("keys")).unwrap(),"Down\n");
        stable_home_step(&mut bridge).await;
        let saved=std::fs::read(root.path().join(RECORD)).unwrap();
        bridge.record=serde_json::from_slice(&saved).unwrap();
        std::fs::write(root.path().join("screen"),"❯ normal chat composer").unwrap();
        for _ in 0..3 {bridge.advance_home_trust().await.unwrap();}
        assert_eq!(std::fs::read_to_string(root.path().join("keys")).unwrap(),"Down\nEnter\n");
        assert!(!bridge.trust_config.exists() && bridge.queue.is_empty());
        assert_eq!(bridge.record.startup_prompt.as_deref(),Some("preserved task"));
        bridge.observe_lifecycle("private-ready",&json!({"hook_event_name":"SessionStart"})).await.unwrap();
        assert!(bridge.record.workspace_trust.is_none());assert_eq!(bridge.queue.len(),1);
        assert!(!sink.lock().unwrap().iter().any(|s|s.contains("workspace_trust_terminal")));
    }

    #[tokio::test]
    async fn legacy_terminal_opening_is_not_consent_and_replaced_process_cannot_receive_enter() {
        let root=tempfile::tempdir().unwrap();let mut bridge=confirming_bridge(root.path(),Arc::new(Mutex::new(Vec::new()))).await;
        let consent=bridge.record.workspace_trust.as_mut().unwrap().confirmation.take();
        bridge.advance_home_trust().await.unwrap();assert!(!root.path().join("keys").exists());
        bridge.record.workspace_trust.as_mut().unwrap().confirmation=consent;
        stable_home_step(&mut bridge).await;
        std::fs::write(root.path().join("identity"),format!("%3\t456\t{}\t0\n",bridge.cwd.display())).unwrap();
        std::fs::write(root.path().join("screen"),dialog(&bridge.cwd,true)).unwrap();
        bridge.advance_home_trust().await.unwrap();
        assert_eq!(std::fs::read_to_string(root.path().join("keys")).unwrap(),"Down\n");
        assert!(bridge.record.workspace_trust.as_ref().unwrap().confirmation.is_none());
    }

    #[tokio::test]
    async fn legacy_terminal_approval_id_is_retired_before_native_consent_can_be_accepted() {
        let root=tempfile::tempdir().unwrap();let sink=Arc::new(Mutex::new(Vec::new()));
        let mut bridge=confirming_bridge(root.path(),sink.clone()).await;
        let request=bridge.record.workspace_trust.as_mut().unwrap();
        request.consent_version=0;request.confirmation=None;
        let old_id=request.id.clone();
        assert!(bridge.decide_workspace_trust(&old_id,ApprovalDecision::AllowOnce).await.unwrap());
        let current=bridge.record.workspace_trust.as_ref().unwrap();
        assert_ne!(current.id,old_id);assert_eq!(current.consent_version,1);
        assert!(current.terminal_started && current.confirmation.is_none());
        assert!(bridge.decide_workspace_trust(&old_id,ApprovalDecision::AllowOnce).await.unwrap());
        bridge.input(Input::Approval {approval_id:old_id.clone(),decision:ApprovalDecision::AllowOnce}).await.unwrap();
        bridge.advance_home_trust().await.unwrap();
        assert!(!root.path().join("keys").exists() && bridge.queue.is_empty());
        let events:Vec<Value>=sink.lock().unwrap().iter().map(|s|serde_json::from_str(s).unwrap()).collect();
        assert!(events.iter().any(|e|e["type"]=="approval_required" && e["approval_id"]!=old_id && e["consent_version"]==1 && e["requires_terminal"]==false));
    }

    #[tokio::test]
    async fn unknown_confirmation_result_does_not_retry_input_or_release_task() {
        let root=tempfile::tempdir().unwrap();let mut bridge=confirming_bridge(root.path(),Arc::new(Mutex::new(Vec::new()))).await;
        std::fs::write(root.path().join("screen"),dialog(&bridge.cwd,true)).unwrap();
        std::fs::write(root.path().join("fail-input"),"").unwrap();
        stable_home_step(&mut bridge).await;
        bridge.record=serde_json::from_slice(&std::fs::read(root.path().join(RECORD)).unwrap()).unwrap();
        bridge.advance_home_trust().await.unwrap();
        assert_eq!(std::fs::read_to_string(root.path().join("keys")).unwrap(),"Enter\n");
        assert!(bridge.record.workspace_trust.as_ref().unwrap().confirmation.as_ref().unwrap().submitted);
        assert!(bridge.queue.is_empty() && !bridge.trust_config.exists());
    }

    #[tokio::test]
    async fn cancelling_home_startup_keeps_the_initial_task_and_stops_only_its_tui() {
        let root = tempfile::tempdir().unwrap();
        let mut bridge = observe::tests::bridge(root.path(), Arc::new(Mutex::new(Vec::new()))).await;
        bridge.cwd = PathBuf::from(std::env::var_os("HOME").unwrap()).canonicalize().unwrap();
        let mut request = Request::new(&bridge.cwd).unwrap();
        request.terminal_started = true;
        let id = request.id.clone();
        bridge.record.workspace_trust = Some(request);
        bridge.record.startup_prompt = Some("preserved".into());
        let calls = root.path().join("calls");
        std::fs::write(&bridge.pane.bin, format!("#!/bin/sh\necho \"$5\" >> {}\n", texo_proto::sh_quote(&calls.to_string_lossy()))).unwrap();
        std::fs::set_permissions(&bridge.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        bridge.decide_workspace_trust(&id, ApprovalDecision::Deny).await.unwrap();
        assert_eq!(std::fs::read_to_string(calls).unwrap(), "has-session\nkill-session\n");
        assert!(bridge.record.startup_cancelled && bridge.record.workspace_trust.is_none());
        assert_eq!(bridge.record.startup_prompt.as_deref(), Some("preserved"));
        assert!(!bridge.trust_config.exists());
    }

    #[tokio::test]
    async fn an_exited_home_tui_reissues_the_same_approval_and_preserves_the_task() {
        let root = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut bridge = observe::tests::bridge(root.path(), sink.clone()).await;
        bridge.cwd = PathBuf::from(std::env::var_os("HOME").unwrap()).canonicalize().unwrap();
        let mut request = Request::new(&bridge.cwd).unwrap();
        request.terminal_started = true;
        let id = request.id.clone();
        bridge.record.workspace_trust = Some(request);
        bridge.record.startup_prompt = Some("preserved".into());
        for name in ["queue", "pending", "responses"] { private_dir(&bridge.run_dir().join(name)).unwrap(); }
        std::fs::write(&bridge.pane.bin, "#!/bin/sh\nexit 1\n").unwrap();
        std::fs::set_permissions(&bridge.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        bridge.tick().await.unwrap();
        let request = bridge.record.workspace_trust.as_ref().unwrap();
        assert_eq!(request.id, id);
        assert!(!request.terminal_started);
        assert_eq!(bridge.record.startup_prompt.as_deref(), Some("preserved"));
        assert!(!bridge.trust_config.exists() && bridge.queue.is_empty());
        let events = sink.lock().unwrap().iter().map(|s|serde_json::from_str::<Value>(s).unwrap()).collect::<Vec<_>>();
        assert!(events.iter().any(|e| e["type"]=="protocol_error" && e["operation"]=="workspace_trust"));
        assert!(events.iter().any(|e| e["type"]=="approval_required" && e["approval_id"]==id));
        assert!(!events.iter().any(|e|e["type"]=="turn_failed" || e["type"]=="approval_resolved"));
    }
}
