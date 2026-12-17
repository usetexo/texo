//! Session-owned command executions. Yielding a tool response never drops a process.
//! Saved results are observations; interrupted executions are never replayed.
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    future::Future,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};
use tokio::sync::{Notify, mpsc};

tokio::task_local! { pub static COMMAND_ID: Arc<Mutex<Option<String>>>; pub static MONITOR: Option<mpsc::Sender<Value>>; }

struct Entry {
    value: Value,
    path: PathBuf,
    abort: Option<tokio::task::AbortHandle>,
}

/// Delivery cursor only. Live commands remain authoritative; this grants no execution permission.
/// Persisted atomically with appended context so recovery cannot silently consume a change.
#[derive(Default, Serialize, Deserialize)]
pub struct ContextCursor {
    generation: usize,
    observed: BTreeMap<String, String>,
}

impl ContextCursor {
    fn changes(&mut self, generation: usize, current: &[Value]) -> Vec<Value> {
        if self.generation != generation {
            self.observed.clear();
            self.generation = generation;
        }
        let ids = current.iter().filter_map(|v| v["command_id"].as_str())
            .collect::<std::collections::BTreeSet<_>>();
        self.observed.retain(|id,_| ids.contains(id.as_str()));
        let mut changes = vec![];
        // All live commands fit in this recent window (at most 16 may run).
        // Older terminal records remain queryable without trickling into every later request.
        for (index,value) in current.iter().enumerate() {
            let Some(id) = value["command_id"].as_str() else { continue; };
            // A formerly observed running command may become interrupted on recovery
            // and sort outside the recent window. Its changed state still needs delivery.
            if index >= 24 && !self.observed.contains_key(id) { continue; }
            let hash = crate::tools::text_hash(&value.to_string());
            if self.observed.get(id) != Some(&hash) {
                self.observed.insert(id.to_owned(),hash);
                changes.push(value.clone());
                if changes.len() == 24 { break; }
            }
        }
        changes
    }
}
#[derive(Clone, Default)]
pub struct Commands {
    entries: Arc<Mutex<BTreeMap<String, Entry>>>,
    changed: Arc<Notify>,
    revision: Arc<AtomicU64>,
    /// A permit is retained when a message arrives just before a wait begins.
    pub steering: Arc<Notify>,
}
impl Commands {
    pub fn recover(&self, session: &Path, redactor: Option<&crate::trace::Trace>) -> Result<()> {
        let dir = session.join("commands");
        if !dir.exists() {
            return Ok(());
        }
        let mut entries = self.entries.lock().unwrap();
        for file in std::fs::read_dir(dir)?.take(1024) {
            let file = file?;
            if file.file_type()?.is_symlink() || !file.file_type()?.is_file() {
                continue;
            }
            let id = file
                .file_name()
                .to_string_lossy()
                .trim_end_matches(".json")
                .to_owned();
            if !valid_id(&id) {
                continue;
            }
            let loaded = (|| -> Result<Value> {
                if file.metadata()?.len() > 512 * 1024 {
                    bail!("Command cache exceeds read budget");
                }
                let value: Value = serde_json::from_slice(&std::fs::read(file.path())?)?;
                if value["command_id"] != id {
                    bail!("Command record ID mismatch");
                }
                Ok(value)
            })();
            let mut value=loaded.unwrap_or_else(|_|json!({"ok":false,"command_id":id,"execution_state":"interrupted",
                "execution_succeeded":null,"check_status":"unreported","error":"Command cache is unreadable or inconsistent; original file preserved. Result unknown; inspect before retrying."}));
            if value["execution_state"] == "running" {
                value = json!({"ok":false,"command_id":id,"execution_state":"interrupted",
                    "execution_succeeded":null,"check_status":"unreported",
                    "error":"Runtime restarted before the result was confirmed. Effects are unknown; inspect before retrying. This command was not replayed."});
                crate::workspace::save(&file.path(), &value)?;
            }
            let value = redactor
                .map(|trace| trace.redact_json(value.clone()))
                .unwrap_or(value);
            entries.insert(
                id,
                Entry {
                    value,
                    path: file.path(),
                    abort: None,
                },
            );
        }
        Ok(())
    }
    #[cfg(test)]
    pub async fn start<F>(
        &self,
        session: &Path,
        run: F,
        yield_ms: u64,
        monitor_output: bool,
    ) -> Result<Value>
    where
        F: Future<Output = Result<Value>> + Send + 'static,
    {
        self.start_scoped(session, run, yield_ms, monitor_output, "finite").await
    }
    pub async fn start_scoped<F>(&self, session: &Path, run: F, yield_ms: u64, monitor_output: bool, lifecycle: &str) -> Result<Value>
    where F: Future<Output = Result<Value>> + Send + 'static {
        if !matches!(lifecycle, "finite" | "service" | "background") { bail!("Unknown command lifecycle"); }
        let lifecycle = lifecycle.to_owned();
        let id = crate::protocol::id("command");
        let dir = session.join("commands");
        crate::workspace::private_dir(&dir)?;
        let path = dir.join(format!("{id}.json"));
        let started_at_ms = crate::trace::now_ms() as u64;
        let value = json!({"ok":true,"command_id":id,"started_at_ms":started_at_ms,"execution_state":"running",
            "execution_succeeded":null,"exit_code":null,"check_status":"unreported","lifecycle":lifecycle,"lifetime":"session_runtime",
            "stdout_output":{"output_id":format!("{id}-stdout")},
            "stderr_output":{"output_id":format!("{id}-stderr")},
            "message":if lifecycle=="service" {"Session-owned service continues until command_stop or runtime exit. Running proves process survival only; establish readiness separately. Use preview_server for HTTP readiness."} else {"Execution continues with its finite timeout. Use command_status rather than rerunning it; only finite required commands block delivery."}});
        {
            let mut entries = self.entries.lock().unwrap();
            if entries
                .values()
                .filter(|e| e.value["execution_state"] == "running")
                .count()
                >= 16
            {
                bail!("At most 16 commands may run in a session");
            }
            while entries.len() >= 256 {
                let oldest = entries
                    .iter()
                    .filter(|(_, e)| e.value["execution_state"] != "running")
                    .min_by_key(|(_, e)| e.value["started_at_ms"].as_u64().unwrap_or(0))
                    .map(|(id, _)| id.clone());
                let Some(oldest) = oldest else {
                    break;
                };
                if let Some(old) = entries.remove(&oldest) {
                    std::fs::remove_file(old.path)?;
                }
            }
            crate::workspace::save(&path, &value)?;
            entries.insert(
                id.clone(),
                Entry {
                    value,
                    path,
                    abort: None,
                },
            );
        }
        let owner = self.clone();
        let command_id = id.clone();
        let trace = crate::trace::context();
        let tool_id = crate::trace::TOOL_ID
            .try_with(Clone::clone)
            .unwrap_or_default();
        let (sender, mut receiver) = mpsc::channel::<Value>(8);
        let redactor = trace.clone();
        let work = async move {
            let run = MONITOR.scope(monitor_output.then_some(sender), run);
            tokio::pin!(run);
            let mut monitoring = monitor_output;
            let result = loop {
                tokio::select! {
                    result=&mut run => break result,
                    event=receiver.recv(), if monitoring => {
                        if let Some(event)=event {
                            let mut entries=owner.entries.lock().unwrap();
                            if let Some(entry)=entries.get_mut(&command_id) {
                                entry.value["monitor_event"]=event;
                                owner.revision.fetch_add(1,Ordering::SeqCst);
                                owner.changed.notify_waiters();
                            }
                        } else { monitoring=false; }
                    }
                }
            };
            let mut value = match result {
                Ok(value) => value,
                Err(error) => {
                    json!({"ok":false,"execution_succeeded":false,"check_status":"unreported","error":format!("{error:#}")})
                }
            };
            value["command_id"] = command_id.clone().into();
            value["started_at_ms"] = started_at_ms.into();
            value["execution_state"] = "completed".into();
            value["lifecycle"] = lifecycle.clone().into();
            let value = redactor
                .map(|trace| trace.redact_json(value.clone()))
                .unwrap_or(value);
            let mut value = value;
            let mut entries = owner.entries.lock().unwrap();
            if let Some(entry) = entries.get_mut(&command_id) {
                // A concurrent explicit stop wins over a late result.
                if entry.value["execution_state"] == "running" {
                    if let Err(error) = crate::workspace::save(&entry.path, &value) {
                        value["persistence_error"] = error.to_string().into();
                    }
                    entry.value = value;
                    entry.abort = None;
                }
            }
            drop(entries);
            owner.revision.fetch_add(1, Ordering::SeqCst);
            owner.changed.notify_waiters();
        };
        let scoped = COMMAND_ID.scope(
            Arc::new(Mutex::new(Some(id.clone()))),
            crate::trace::TOOL_ID.scope(tool_id, work),
        );
        let task = tokio::spawn(async move {
            if let Some(trace) = trace {
                crate::trace::CURRENT.scope(trace, scoped).await
            } else {
                scoped.await
            }
        });
        {
            let mut entries = self.entries.lock().unwrap();
            let entry = entries.get_mut(&id).unwrap();
            if entry.value["execution_state"] == "running" {
                entry.abort = Some(task.abort_handle());
            }
        }
        self.status(&id, yield_ms).await
    }
    pub async fn status(&self, id: &str, wait_ms: u64) -> Result<Value> {
        if !valid_id(id) {
            bail!("Invalid command ID");
        }
        let revision = self.revision();
        let deadline = tokio::time::Instant::now() + Duration::from_millis(wait_ms.min(30000));
        loop {
            let notified = self.changed.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            let value = self
                .entries
                .lock()
                .unwrap()
                .get(id)
                .context("Unknown command in this session")?
                .value
                .clone();
            if value["execution_state"] != "running"
                || self.revision() != revision
                || tokio::time::Instant::now() >= deadline
            {
                return Ok(value);
            }
            tokio::select! {
                _ = &mut notified => {},
                _ = self.steering.notified() => return Ok(value),
                _ = tokio::time::sleep_until(deadline) => return Ok(value),
            }
        }
    }
    pub fn stop(&self, id: &str) -> Result<Value> {
        let mut entries = self.entries.lock().unwrap();
        let entry = entries
            .get_mut(id)
            .context("Unknown command in this session")?;
        if entry.value["execution_state"] == "running" {
            if let Some(abort) = entry.abort.take() {
                abort.abort();
            }
            entry.value = json!({"ok":false,"command_id":id,"execution_state":"cancelled",
                "execution_succeeded":null,"check_status":"unreported",
                "error":"Explicitly stopped. The command may have partially executed; inspect before retrying."});
            crate::workspace::save(&entry.path, &entry.value)?;
        }
        let value = entry.value.clone();
        drop(entries);
        self.changed.notify_waiters();
        Ok(value)
    }
    pub fn stop_all(&self) -> Result<()> {
        let ids = self.running();
        for id in ids {
            self.stop(&id)?;
        }
        Ok(())
    }
    pub fn revision(&self) -> u64 {
        self.revision.load(Ordering::SeqCst)
    }
    pub fn running(&self) -> Vec<String> {
        self.entries
            .lock()
            .unwrap()
            .iter()
            .filter(|(_, e)| e.value["execution_state"] == "running")
            .map(|(id, _)| id.clone())
            .collect()
    }
    pub fn blocking(&self) -> Vec<String> {
        self.entries.lock().unwrap().iter().filter(|(_,e)|e.value["execution_state"]=="running" && e.value["lifecycle"].as_str().unwrap_or("finite")=="finite").map(|(id,_)|id.clone()).collect()
    }
    pub fn context(&self) -> Vec<Value> {
        self.snapshot(24)
    }
    pub fn context_changes(&self, cursor: &mut ContextCursor, generation: usize, include_monitor: bool) -> Vec<Value> {
        let mut current=self.snapshot(usize::MAX);
        if !include_monitor {
            for command in &mut current { command.as_object_mut().unwrap().remove("monitor_event"); }
        }
        cursor.changes(generation, &current)
    }
    fn snapshot(&self, limit: usize) -> Vec<Value> {
        let entries = self.entries.lock().unwrap();
        let mut sorted = entries.iter().collect::<Vec<_>>();
        sorted.sort_by_key(|(_, e)| {
            (
                e.value["execution_state"] == "running",
                e.value["started_at_ms"].as_u64().unwrap_or(0),
            )
        });
        sorted.into_iter().rev().take(limit).map(|(id,e)|json!({
            "command_id":id,"lifecycle":e.value["lifecycle"],"lifetime":"session_runtime","execution_state":e.value["execution_state"],"exit_code":e.value["exit_code"],
            "check_status":e.value["check_status"],"ok":e.value["ok"],"monitor_event":e.value["monitor_event"]})).collect()
    }
}
fn valid_id(id: &str) -> bool {
    id.strip_prefix("command-")
        .is_some_and(|s| s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()))
}

#[cfg(test)]
mod lifecycle_tests {
    use super::*;
    #[test]
    fn cursor_tracks_the_projection_actually_delivered_under_source_policy() {
        let commands=Commands::default(); let mut cursor=ContextCursor::default();
        commands.entries.lock().unwrap().insert("one".into(),Entry {path:PathBuf::new(),abort:None,
            value:json!({"command_id":"one","execution_state":"completed","monitor_event":{"status":"observed"}})});
        assert!(commands.context_changes(&mut cursor,0,false)[0].get("monitor_event").is_none());
        assert!(commands.context_changes(&mut cursor,0,false).is_empty());
        assert_eq!(commands.context_changes(&mut cursor,0,true)[0]["monitor_event"]["status"],"observed");
        assert!(commands.context_changes(&mut cursor,0,true).is_empty());
    }
    #[test]
    fn context_deltas_survive_restart_and_refresh_after_compaction_without_repeating_terminal_jobs() {
        let mut cursor=ContextCursor::default();
        let mut current=vec![json!({"command_id":"one","execution_state":"running"})];
        assert_eq!(cursor.changes(0,&current),current);
        assert!(cursor.changes(0,&current).is_empty());
        current[0]["execution_state"]="completed".into();
        assert_eq!(cursor.changes(0,&current),current);
        let mut restored:ContextCursor=serde_json::from_value(serde_json::to_value(cursor).unwrap()).unwrap();
        assert!(restored.changes(0,&current).is_empty());
        current.insert(0,json!({"command_id":"two","execution_state":"running","monitor_event":null}));
        assert_eq!(restored.changes(0,&current),vec![current[0].clone()]);
        current[0]["monitor_event"]=json!({"status":"changed"});
        assert_eq!(restored.changes(0,&current),vec![current[0].clone()]);
        assert_eq!(restored.changes(1,&current),current);
        assert!(restored.changes(1,&current).is_empty());
    }
    #[test]
    fn bounded_deltas_do_not_consume_omitted_changes() {
        let mut cursor=ContextCursor::default();
        let current=(0..30).map(|n|json!({"command_id":n.to_string(),"execution_state":"interrupted"})).collect::<Vec<_>>();
        assert_eq!(cursor.changes(0,&current),current[..24]);
        assert!(cursor.changes(0,&current).is_empty());
        // Previously omitted records are not marked delivered; if they enter the
        // recent window they are sent once, without resending unchanged entries.
        let reordered=current[24..].iter().chain(current[..24].iter()).cloned().collect::<Vec<_>>();
        assert_eq!(cursor.changes(0,&reordered),current[24..]);
        assert!(cursor.changes(0,&reordered).is_empty());
        let mut changed=reordered;
        changed.last_mut().unwrap()["execution_state"]="completed".into();
        assert_eq!(cursor.changes(0,&changed),vec![changed.last().unwrap().clone()]);
        cursor.changes(0,&[]);
        assert!(cursor.observed.is_empty());
    }
    #[tokio::test]
    async fn only_required_finite_jobs_block_delivery_and_service_stop_is_scoped() {
        let temp=tempfile::tempdir().unwrap();let commands=Commands::default();
        let finite=commands.start_scoped(temp.path(),std::future::pending(),0,false,"finite").await.unwrap();
        let service=commands.start_scoped(temp.path(),std::future::pending(),0,false,"service").await.unwrap();
        let background=commands.start_scoped(temp.path(),std::future::pending(),0,false,"background").await.unwrap();
        assert_eq!(commands.blocking(),vec![finite["command_id"].as_str().unwrap().to_owned()]);
        commands.stop(service["command_id"].as_str().unwrap()).unwrap();assert_eq!(commands.running().len(),2);
        commands.stop(background["command_id"].as_str().unwrap()).unwrap();commands.stop(finite["command_id"].as_str().unwrap()).unwrap();
    }
}
