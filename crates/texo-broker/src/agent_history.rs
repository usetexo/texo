//! Read model for panel sessions. The runtime journal remains authoritative; this
//! cache reads only appended complete lines. Existing hosts need no restart.
use std::collections::{BTreeMap, BTreeSet, HashMap, VecDeque};
use std::io::{BufRead, Read, Seek, SeekFrom};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use anyhow::{Context, Result, bail};
use texo_proto::attach::HostFrame;
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;
use sha2::{Digest, Sha256};

#[path = "agent_history/draft_proof.rs"]
mod draft_proof;

#[derive(serde::Serialize, serde::Deserialize)]
struct SavedEpoch {
    device: u64,
    inode: u64,
    first: String,
    length: u64,
    epoch: String,
}

static TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

fn first_line_hash(file: &mut std::fs::File) -> Result<(String, bool)> {
    file.seek(SeekFrom::Start(0))?;
    let mut first = Vec::new();
    std::io::BufReader::new(&mut *file).read_until(b'\n', &mut first)?;
    let complete = first.ends_with(b"\n");
    Ok((format!("{:x}", Sha256::digest(&first)), complete))
}

fn boundary_hash(file: &mut std::fs::File, offset: u64) -> Result<String> {
    let start = offset.saturating_sub(256);
    let len = (offset - start) as usize;
    file.seek(SeekFrom::Start(start))?;
    let mut buf = vec![0u8; len];
    file.read_exact(&mut buf)?;
    Ok(format!("{:x}", Sha256::digest(&buf)))
}

/// A broker restart/cache eviction is not a new conversation generation. Keep
/// pagination keys stable without ever modifying the authoritative journal.
fn stable_epoch(path: &Path, file: &mut std::fs::File, meta: &std::fs::Metadata, force_new: bool) -> Result<(String, SavedEpoch, bool)> {
    let (first, complete) = first_line_hash(file)?;
    let sidecar = path.with_extension("panel-epoch.json");
    let previous = std::fs::read(&sidecar).ok().and_then(|b| serde_json::from_slice::<SavedEpoch>(&b).ok());
    let previous_stamp = previous.as_ref().and_then(|p| p.epoch.split('-').next()).and_then(|v| u128::from_str_radix(v,16).ok()).unwrap_or(0);
    let epoch = previous.filter(|p| !force_new && p.device == meta.dev() && p.inode == meta.ino() && p.first == first && meta.len() >= p.length)
        .map(|p| p.epoch).unwrap_or_else(|| {
            let stamp = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_nanos().max(previous_stamp.saturating_add(1));
            format!("{stamp:032x}-{}-{}", meta.dev(), meta.ino())
        });
    let record = SavedEpoch { device: meta.dev(), inode: meta.ino(), first, length: meta.len(), epoch: epoch.clone() };
    Ok((epoch, record, complete))
}

fn save_epoch(path: &Path, record: &SavedEpoch) -> Result<()> {
    use std::os::unix::fs::OpenOptionsExt;
    use std::io::Write;
    let file = path.with_extension("panel-epoch.json");
    let seq = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp = file.with_extension(format!("{}.{seq}.tmp", std::process::id()));
    let mut out = std::fs::OpenOptions::new().create(true).truncate(true).write(true).mode(0o600).open(&tmp)?;
    if let Err(err) = out.write_all(&serde_json::to_vec(record)?) {
        let _ = std::fs::remove_file(&tmp);
        return Err(err.into());
    }
    if let Err(err) = std::fs::rename(&tmp, &file) {
        let _ = std::fs::remove_file(&tmp);
        return Err(err.into());
    }
    Ok(())
}

const PROJECTION_CACHE_VERSION: u32 = 2;
const CHECKPOINT_MIN_BYTES: u64 = 256 * 1024;
const CHECKPOINT_MAX_BYTES: usize = 64 * 1024 * 1024;
const JOURNAL_BUF_CAPACITY: usize = 256 * 1024;

#[derive(serde::Serialize, serde::Deserialize)]
struct SavedProjection {
    version: u32,
    device: u64,
    inode: u64,
    first: String,
    tail_hash: String,
    offset: u64,
    epoch: String,
    sequence: u64,
    human_sequence: u64,
    session_end: u64,
    rows: BTreeMap<u64, Value>,
    user_turns: BTreeSet<u64>,
    requests: HashMap<String, u64>,
    task_metadata: HashMap<u64, Value>,
    text: HashMap<String, u64>,
    state: HashMap<String, Value>,
    confirmed_permission: Option<Value>,
    pending: HashMap<String, Value>,
    tool_requests: HashMap<String, u64>,
    active_tools: HashMap<String, Vec<Value>>,
    tail: VecDeque<Value>,
    antigravity: bool,
    minimax: bool,
    replay_tools: HashMap<String, u64>,
    replay_items: HashMap<String, Value>,
    replay_cursor: Option<u64>,
    rewritten_at: u64,
}

fn checkpoint_path(path: &Path) -> PathBuf {
    path.with_extension("panel-projection.json")
}

fn load_checkpoint(
    path: &Path,
    file: &mut std::fs::File,
    file_id: (u64, u64),
    first_hash: &str,
    epoch: &str,
    file_len: u64,
) -> Option<(u64, Projection)> {
    let cache_file = std::fs::File::open(checkpoint_path(path)).ok()?;
    let meta = cache_file.metadata().ok()?;
    if meta.len() as usize > CHECKPOINT_MAX_BYTES {
        return None;
    }
    let reader = std::io::BufReader::with_capacity(JOURNAL_BUF_CAPACITY, cache_file);
    let saved: SavedProjection = serde_json::from_reader(reader).ok()?;
    if saved.version != PROJECTION_CACHE_VERSION
        || saved.device != file_id.0
        || saved.inode != file_id.1
        || saved.first != first_hash
        || saved.epoch != epoch
        || saved.offset == 0
        || saved.offset > file_len
    {
        return None;
    }
    let actual_tail = boundary_hash(file, saved.offset).ok()?;
    if actual_tail != saved.tail_hash {
        return None;
    }
    let projection = Projection {
        fork: None,
        sequence: saved.sequence,
        human_sequence: saved.human_sequence,
        session_end: saved.session_end,
        rows: saved.rows,
        user_turns: saved.user_turns,
        requests: saved.requests,
        task_metadata: saved.task_metadata,
        text: saved.text,
        state: saved.state,
        confirmed_permission: saved.confirmed_permission,
        pending: saved.pending,
        tool_requests: saved.tool_requests,
        active_tools: saved.active_tools,
        tail: saved.tail,
        antigravity: saved.antigravity,
        legacy_antigravity_failure: None,
        minimax: saved.minimax,
        legacy_minimax_profile: None,
        legacy_minimax_models: None,
        replay_tools: saved.replay_tools,
        replay_items: saved.replay_items,
        replay_cursor: saved.replay_cursor,
        rewritten_at: saved.rewritten_at,
    };
    Some((saved.offset, projection))
}

#[derive(serde::Serialize)]
struct SavedProjectionRef<'a> {
    version: u32,
    device: u64,
    inode: u64,
    first: &'a str,
    tail_hash: &'a str,
    offset: u64,
    epoch: &'a str,
    sequence: u64,
    human_sequence: u64,
    session_end: u64,
    rows: &'a BTreeMap<u64, Value>,
    user_turns: &'a BTreeSet<u64>,
    requests: &'a HashMap<String, u64>,
    task_metadata: &'a HashMap<u64, Value>,
    text: &'a HashMap<String, u64>,
    state: &'a HashMap<String, Value>,
    confirmed_permission: &'a Option<Value>,
    pending: &'a HashMap<String, Value>,
    tool_requests: &'a HashMap<String, u64>,
    active_tools: &'a HashMap<String, Vec<Value>>,
    tail: &'a VecDeque<Value>,
    antigravity: bool,
    minimax: bool,
    replay_tools: &'a HashMap<String, u64>,
    replay_items: &'a HashMap<String, Value>,
    replay_cursor: Option<u64>,
    rewritten_at: u64,
}

fn save_checkpoint(path: &Path, journal: &Journal) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    if !journal.has_first_line || journal.offset == 0 || !journal.projection.can_checkpoint() {
        return Ok(());
    }
    let mut source = std::fs::File::open(path)?;
    let meta = source.metadata()?;
    if (meta.dev(), meta.ino()) != journal.file_id || meta.len() < journal.offset {
        return Ok(());
    }
    let tail_hash = boundary_hash(&mut source, journal.offset)?;
    let p = &journal.projection;
    let saved = SavedProjectionRef {
        version: PROJECTION_CACHE_VERSION,
        device: journal.file_id.0,
        inode: journal.file_id.1,
        first: &journal.first_hash,
        tail_hash: &tail_hash,
        offset: journal.offset,
        epoch: &journal.epoch,
        sequence: p.sequence,
        human_sequence: p.human_sequence,
        session_end: p.session_end,
        rows: &p.rows,
        user_turns: &p.user_turns,
        requests: &p.requests,
        task_metadata: &p.task_metadata,
        text: &p.text,
        state: &p.state,
        confirmed_permission: &p.confirmed_permission,
        pending: &p.pending,
        tool_requests: &p.tool_requests,
        active_tools: &p.active_tools,
        tail: &p.tail,
        antigravity: p.antigravity,
        minimax: p.minimax,
        replay_tools: &p.replay_tools,
        replay_items: &p.replay_items,
        replay_cursor: p.replay_cursor,
        rewritten_at: p.rewritten_at,
    };
    let bytes = serde_json::to_vec(&saved)?;
    if bytes.len() > CHECKPOINT_MAX_BYTES {
        return Ok(());
    }
    let file = checkpoint_path(path);
    let seq = TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp = file.with_extension(format!("{}.{seq}.tmp", std::process::id()));
    let mut out = std::fs::OpenOptions::new().create(true).truncate(true).write(true).mode(0o600).open(&tmp)?;
    if let Err(err) = out.write_all(&bytes) {
        let _ = std::fs::remove_file(&tmp);
        return Err(err.into());
    }
    if let Err(err) = std::fs::rename(&tmp, &file) {
        let _ = std::fs::remove_file(&tmp);
        return Err(err.into());
    }
    Ok(())
}

#[derive(serde::Deserialize)]
struct FastDelta<'a> {
    seq: u64,
    #[serde(rename = "type")]
    kind: &'a str,
    #[serde(default)]
    item: &'a str,
    #[serde(default)]
    text: std::borrow::Cow<'a, str>,
}

fn contains_bytes(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}

fn looks_like_text_delta(line: &[u8]) -> bool {
    line.len() <= 16 * 1024
        && (contains_bytes(line, b"\"assistant_delta\"") || contains_bytes(line, b"\"reasoning_delta\""))
}

enum TailSlot {
    Parsed(Value),
    Raw(Vec<u8>),
}

const RESUME_EVENTS: usize = 1000;
const PAGE_ROWS: usize = 200;
const PAGE_BYTES: usize = 2 * 1024 * 1024;
const INITIAL_PAGE_TURNS: usize = 10;
const OLDER_PAGE_TURNS: usize = 20;
// Opened histories are rebuildable read models, not execution state. A count
// limit alone can retain sixteen very large transcripts for the broker's life.
const CACHE_IDLE_TTL: std::time::Duration = std::time::Duration::from_secs(5 * 60);

#[derive(Default)]
pub struct HistoryCache {
    entries: Mutex<HashMap<PathBuf, CacheEntry>>,
    observations: bool,
}

struct CacheEntry {
    journal: Arc<Mutex<Option<Journal>>>,
    used: std::time::Instant,
}

struct LegacyAntigravityFailure {
    row_id: u64,
    message_seq: u64,
    text_key: String,
    event: texo_agent_protocol::Event,
}

#[derive(Default)]
struct Projection {
    fork: Option<texo_agent_protocol::ForkSelectionHistory>,
    sequence: u64,
    human_sequence: u64,
    session_end: u64,
    rows: BTreeMap<u64, Value>,
    user_turns: BTreeSet<u64>,
    requests: HashMap<String, u64>,
    task_metadata: HashMap<u64, Value>,
    text: HashMap<String, u64>,
    state: HashMap<String, Value>,
    confirmed_permission: Option<Value>,
    pending: HashMap<String, Value>,
    tool_requests: HashMap<String, u64>,
    active_tools: HashMap<String, Vec<Value>>,
    tail: VecDeque<Value>,
    antigravity: bool,
    legacy_antigravity_failure: Option<LegacyAntigravityFailure>,
    minimax: bool,
    legacy_minimax_profile: Option<Box<texo_agent_protocol::minimax_models::Profile>>,
    legacy_minimax_models: Option<Vec<Value>>,
    replay_tools: HashMap<String, u64>,
    replay_items: HashMap<String, Value>,
    replay_cursor: Option<u64>,
    rewritten_at: u64,
}

fn seq(v: &Value) -> u64 {
    v["seq"].as_u64().unwrap_or(0)
}
fn kind(v: &Value) -> &str {
    v["type"].as_str().unwrap_or("")
}

impl Projection {
    fn can_checkpoint(&self) -> bool {
        self.fork.is_none()
            && self.legacy_antigravity_failure.is_none()
            && self.legacy_minimax_profile.is_none()
            && self.legacy_minimax_models.is_none()
    }

    fn try_apply_delta_line(&mut self, line: &[u8]) -> Result<bool> {
        if self.fork.is_some() || !looks_like_text_delta(line) {
            return Ok(false);
        }
        let Ok(delta) = serde_json::from_slice::<FastDelta<'_>>(line) else {
            return Ok(false);
        };
        let role = match delta.kind {
            "assistant_delta" => "assistant",
            "reasoning_delta" => "reasoning",
            _ => return Ok(false),
        };
        if delta.seq == 0 {
            return Ok(true);
        }
        if delta.seq <= self.sequence {
            bail!("Session log sequence moved backwards; cannot resume safely");
        }
        if delta.item.is_empty() {
            return Ok(false);
        }
        let key = format!("{role}:{}", delta.item);
        if self.antigravity && self.replay_items.contains_key(&key) {
            return Ok(false);
        }
        let Some(&id) = self.text.get(&key) else {
            return Ok(false);
        };
        let Some(row) = self.rows.get_mut(&id) else {
            return Ok(false);
        };
        let Some(Value::String(text)) = row.get_mut("text") else {
            return Ok(false);
        };
        self.sequence = delta.seq;
        self.legacy_antigravity_failure = None;
        text.push_str(&delta.text);
        row["streaming"] = Value::Bool(true);
        Ok(true)
    }

    fn text_key(v: &Value) -> Option<String> {
        let role = match kind(v) {
            "assistant_delta" | "assistant_message" => "assistant",
            "reasoning_delta" | "reasoning_message" => "reasoning",
            _ => return None,
        };
        Some(format!("{role}:{}", v["item"].as_str().filter(|s| !s.is_empty())?))
    }

    fn plain_text(v: &Value) -> bool {
        matches!(kind(v), "assistant_message" | "reasoning_message")
            && Self::text_key(v).is_some()
            && v["streaming"] != true
            && v["images"].as_array().is_none_or(Vec::is_empty)
            && v["files"].as_array().is_none_or(Vec::is_empty)
    }

    fn replay_boundary(v: &Value) -> bool {
        matches!(kind(v), "tool_requested" | "user_message" | "agent_message"
            | "session_started" | "turn_started" | "turn_completed" | "turn_failed" | "turn_cancelled"
            | "notice" | "protocol_error" | "plan_updated" | "subagent_started" | "subagent_progress" | "subagent_completed")
    }

    fn text_before(&self, end: u64) -> Vec<u64> {
        let mut ids = self.rows.range(..end).rev()
            .take_while(|(_, v)| !Self::replay_boundary(v))
            .filter(|(_, v)| Self::plain_text(v)).map(|(id, _)| *id).collect::<Vec<_>>();
        ids.reverse();
        ids
    }

    fn same_text(&self, left: u64, right: u64) -> bool {
        let a = &self.rows[&left];
        let b = &self.rows[&right];
        kind(a) == kind(b) && a["text"] == b["text"]
    }

    fn hide_replayed_text(&mut self, ids: &[u64], at: u64) {
        for id in ids {
            if let Some(v) = self.rows.remove(id) {
                if let Some(key) = Self::text_key(&v) { self.replay_items.insert(key, v); }
            }
        }
        if !ids.is_empty() {
            self.tail.retain(|v| Self::text_key(v).is_none_or(|key| !self.replay_items.contains_key(&key)));
            // Earlier deltas may already be visible. A snapshot replaces them;
            // an ordinary append-only delta cannot remove an existing UI row.
            self.rewritten_at = at;
        }
    }

    fn reconcile_replayed_tool(&mut self, v: &Value) {
        if !self.antigravity { return; }
        self.replay_cursor = None;
        let Some(call) = v["call_id"].as_str().filter(|s| !s.is_empty()) else { return; };
        if v["name"].as_str().is_none_or(str::is_empty) || !v["summary"].is_string() { return; }
        let n = seq(v);
        let old = *self.replay_tools.entry(call.to_owned()).or_insert(n);
        let Some(source) = self.rows.get(&old).filter(|source| old < n
            && source["name"] == v["name"] && source["summary"] == v["summary"]) else { return; };
        let old = seq(source);
        let before = self.text_before(old);
        let current = self.text_before(n);
        // Text alone is never a replay identity. Require the same provider tool
        // ID and payload, plus an exact ordered block of public text.
        if current.is_empty() || (before.len() == current.len()
            && before.iter().zip(&current).all(|(a, b)| a < b && self.same_text(*a, *b))) {
            self.hide_replayed_text(&current, n);
            self.replay_cursor = Some(old);
        }
    }

    fn reconcile_replayed_tail(&mut self, id: u64, at: u64) {
        let Some(cursor) = self.replay_cursor else { return; };
        if !Self::plain_text(&self.rows[&id]) { self.replay_cursor = None; return; }
        let next = self.rows.range((std::ops::Bound::Excluded(cursor), std::ops::Bound::Excluded(id)))
            .take_while(|(_, v)| !Self::replay_boundary(v))
            .find(|(_, v)| Self::plain_text(v)).map(|(n, _)| *n);
        if let Some(source) = next.filter(|source| self.same_text(*source, id)) {
            self.hide_replayed_text(&[id], at);
            self.replay_cursor = Some(source);
        } else { self.replay_cursor = None; }
    }

    fn is_superseded_antigravity_tail_event(v: &Value, pending: &LegacyAntigravityFailure) -> bool {
        Self::text_key(v).as_deref() == Some(pending.text_key.as_str())
            || (matches!(kind(v), "assistant_delta" | "assistant_message")
                && (seq(v) == pending.row_id || seq(v) == pending.message_seq))
    }

    fn remove_superseded_antigravity_notice(
        &mut self,
        pending: &LegacyAntigravityFailure,
        at: u64,
        pending_tail: Option<&mut VecDeque<TailSlot>>,
    ) {
        self.rows.remove(&pending.row_id);
        self.text.remove(&pending.text_key);
        self.tail
            .retain(|e| !Self::is_superseded_antigravity_tail_event(e, pending));
        if let Some(tail) = pending_tail {
            tail.retain(|slot| match slot {
                TailSlot::Parsed(v) => !Self::is_superseded_antigravity_tail_event(v, pending),
                TailSlot::Raw(raw) => serde_json::from_slice::<Value>(raw)
                    .ok()
                    .is_none_or(|v| !Self::is_superseded_antigravity_tail_event(&v, pending)),
            });
        }
        self.rewritten_at = at;
    }

    #[cfg(test)]
    fn apply(&mut self, v: Value) -> Result<()> {
        self.apply_with_tail(v, None, false)
    }

    fn apply_with_tail(&mut self, mut v: Value, mut pending_tail: Option<&mut VecDeque<TailSlot>>, skip_tail: bool) -> Result<()> {
        let rewritten_before = self.rewritten_at;
        let n = seq(&v);
        if n == 0 {
            return Ok(());
        }
        if n <= self.sequence {
            bail!("Session log sequence moved backwards; cannot resume safely");
        }
        self.sequence = n;
        if self.fork.as_mut().is_some_and(|fork| fork.suppresses(&v)) {
            return Ok(());
        }
        if kind(&v) == "session_started" {
            self.antigravity = v["agent"] == "antigravity";
            self.minimax = v["agent"] == "minimax";
            self.legacy_minimax_models = None;
            if !self.antigravity {
                self.legacy_antigravity_failure = None;
            }
        }
        // Old Antigravity hosts journalled a standalone provider notice immediately
        // before end_turn (or before turn_failed in pre-hold hosts). Project that pair
        // without changing the stored journal.
        if self.antigravity {
            match kind(&v) {
                "turn_completed" if v["cancelled"] != true => {
                    if let Some(pending) = self.legacy_antigravity_failure.take() {
                        v.as_object_mut().unwrap().remove("background");
                        v["type"] = json!(pending.event.kind);
                        v.as_object_mut().unwrap().extend(pending.event.fields.as_object().unwrap().clone());
                        self.remove_superseded_antigravity_notice(
                            &pending,
                            n,
                            pending_tail.as_deref_mut(),
                        );
                    }
                }
                "turn_failed" => {
                    if let Some(pending) = self.legacy_antigravity_failure.take() {
                        let expected_code = pending.event.fields["code"].as_str().unwrap_or("");
                        let same_code = !expected_code.is_empty()
                            && v["code"].as_str() == Some(expected_code);
                        let same_message = v["message"].as_str().is_some_and(|m| {
                            let clean = m.trim();
                            let clean = clean.strip_prefix("⚠ ").unwrap_or(clean);
                            Some(clean) == pending.event.fields["message"].as_str()
                        });
                        if same_code || same_message {
                            self.remove_superseded_antigravity_notice(
                                &pending,
                                n,
                                pending_tail.as_deref_mut(),
                            );
                            if let Some(clean) = v["message"]
                                .as_str()
                                .and_then(|m| m.trim().strip_prefix("⚠ "))
                                .map(str::to_owned)
                            {
                                v["message"] = json!(clean);
                            }
                        }
                    }
                }
                "tasks_updated"
                | "tool_completed"
                | "approval_resolved"
                | "context_usage"
                | "rate_limit"
                | "model_activity"
                | "usage_update" => {}
                _ => {
                    self.legacy_antigravity_failure = None;
                }
            }
        }
        if self.minimax {
            self.project_minimax_models(&mut v);
        }
        if kind(&v) == "session_ended" {
            self.session_end = n;
        }
        if self.antigravity && let Some(key) = Self::text_key(&v)
            && let Some(hidden) = self.replay_items.get(&key) {
            if (Self::plain_text(&v) && hidden["text"] == v["text"])
                || (kind(&v).ends_with("_delta") && v["text"].as_str().is_none_or(str::is_empty)) {
                return Ok(());
            }
            // A provider can correct a completed item. Restore it if the content
            // diverges; confirmed replay is not permission to discard new text.
            let hidden = self.replay_items.remove(&key).unwrap();
            self.rows.insert(seq(&hidden), hidden);
            self.replay_cursor = None;
            self.rewritten_at = n;
        }
        if !skip_tail {
            if let Some(tail) = pending_tail.as_deref_mut() {
                tail.push_back(TailSlot::Parsed(v.clone()));
                while tail.len() > RESUME_EVENTS {
                    tail.pop_front();
                }
            } else {
                self.tail.push_back(v.clone());
                while self.tail.len() > RESUME_EVENTS {
                    self.tail.pop_front();
                }
            }
        }
        let t = kind(&v).to_owned();
        if matches!(t.as_str(), "session_started" | "user_message" | "agent_message"
            | "turn_started" | "turn_completed" | "turn_failed" | "turn_cancelled") {
            self.replay_cursor = None;
        }
        if t=="user_message" && v["origin"]!="texo_supervision" {self.human_sequence=n;}
        if matches!(t.as_str(), "cancel_requested" | "turn_cancelled") || (t == "turn_completed" && v["cancelled"] == true) { self.state.insert("cancel".into(), v.clone()); }
        if t == "task_control_receipt" {
            if let (Some(epoch),Some(id))=(v["request"]["runtime_epoch"].as_str(),v["request"]["request_id"].as_str()) {
                self.state.insert(format!("task_control/{epoch}/{id}"),v.clone());
            }
        }
        let state_key = match t.as_str() {
            "session_started" => Some("session"),
            "title" => Some("title"),
            "model_catalog" => Some("models"),
            "model_selected" => Some("model"),
            "permission_modes" => Some("permissions"),
            "permission_mode_selected" => Some("permission"),
            "configuration_applied"
                if (v["provisional"] == true
                    || (matches!(
                        v["source"].as_str(),
                        Some("antigravity" | "opencode" | "grok" | "minimax" | "kimi" | "deepseek")
                    ) && v.get("model").is_none()))
                    && self
                        .state
                        .get("configuration")
                        .is_some_and(|prev| kind(prev) == "configuration_error") =>
            {
                None
            }
            "configuration_applied" | "configuration_required" | "configuration_error" => {
                Some("configuration")
            }
            "rate_limit" => Some("rate_limit"),
            "context_usage" => Some("context_usage"),
            "tasks_updated" => Some("tasks"),
            "task_control_storage_error" | "task_control_storage_recovered" => Some("task_control_storage"),
            "turn_started" => Some("turn_start"),
            "model_activity" => Some("model_activity"),
            "turn_completed" | "turn_cancelled" | "turn_failed" | "background_started" | "background_cleared" => Some("turn_end"),
            _ => None,
        };
        if let Some(key) = state_key {
            let mut current = v.clone();
            // Quota updates are sparse: retain windows omitted by this event.
            if key == "rate_limit" && v["replace"] != true {
                if let Some(previous) = self.state.get(key).and_then(Value::as_object) {
                    for (field, old) in previous {
                        if current.get(field).is_none() {
                            current[field] = old.clone();
                        }
                    }
                    if let (Some(old), Some(new)) = (
                        previous.get("windows").and_then(Value::as_array),
                        v["windows"].as_array(),
                    ) {
                        let mut windows: BTreeMap<String, Value> = old
                            .iter()
                            .filter_map(|w| w["id"].as_str().map(|id| (id.to_owned(), w.clone())))
                            .collect();
                        for w in new {
                            if let Some(id) = w["id"].as_str() {
                                windows.insert(id.to_owned(), w.clone());
                            }
                        }
                        current["windows"] = json!(windows.into_values().collect::<Vec<_>>());
                    }
                }
            }
            self.state.insert(key.into(), current);
            if key == "permission" && v["pending"] != true {
                self.confirmed_permission = Some(v.clone());
            }
        }
        if let Some(id) = v["call_id"].as_str().map(str::to_owned) {
            match t.as_str() {
                "tool_requested" => {
                    self.reconcile_replayed_tool(&v);
                    self.tool_requests.insert(id.clone(), n);
                    self.active_tools.insert(id, vec![v.clone()]);
                }
                "tool_started" | "approval_required" | "user_input_required" | "approval_review_started" | "approval_reviewed" => {
                    if let Some(events) = self.active_tools.get_mut(&id) {
                        events.retain(|old| kind(old) != t);
                        events.push(v.clone());
                    }
                }
                "tool_completed" | "tool_reused" => {
                    self.active_tools.remove(&id);
                }
                "approval_resolved" if v["decision"] == "deny" => {
                    self.active_tools.remove(&id);
                }
                _ => {}
            }
        }
        match t.as_str() {
            "session_started" | "turn_completed" | "turn_cancelled" | "turn_failed" => {
                // Async questions belong to the conversation, not its current turn.
                self.pending.retain(|_, pending| t != "session_started" && pending["delivery"] == "async");
                self.active_tools.clear();
                self.state.remove("model_activity");
                if t == "session_started" { self.state.remove("tasks"); }
            }
            "background_started" => {
                self.state.remove("model_activity");
            }
            "background_cleared" => {
                self.active_tools.clear();
                self.state.remove("model_activity");
            }
            "approval_required" => {
                self.pending
                    .insert(format!("approval:{}", v["approval_id"]), v.clone());
            }
            "user_input_required" => {
                self.pending
                    .insert(format!("input:{}", v["request_id"]), v.clone());
            }
            "approval_resolved" | "approval_skipped" | "approval_ignored" => {
                self.pending
                    .remove(&format!("approval:{}", v["approval_id"]));
            }
            "user_input_resolved" => {
                self.pending.remove(&format!("input:{}", v["request_id"]));
            }
            _ => {}
        }
        match t.as_str() {
            "assistant_delta" | "assistant_message" | "reasoning_delta" | "reasoning_message" => {
                let role = if t.starts_with("assistant") {
                    "assistant"
                } else {
                    "reasoning"
                };
                // Providers without item IDs can only merge adjacent text deltas.
                let item = v["item"].as_str().unwrap_or("");
                let key = if item.is_empty() {
                    let previous = self.rows.last_key_value().filter(|(_, row)| {
                        kind(row) == format!("{role}_message")
                            && row["item"].as_str().unwrap_or("").is_empty()
                    });
                    format!(
                        "{role}:anonymous:{}",
                        previous.map(|(id, _)| *id).unwrap_or(n)
                    )
                } else {
                    format!("{role}:{item}")
                };
                let id = *self.text.entry(key.clone()).or_insert(n);
                if t.ends_with("_delta") {
                    if let Some(row) = self.rows.get_mut(&id) {
                        if let Some(Value::String(text)) = row.get_mut("text") {
                            text.push_str(v["text"].as_str().unwrap_or(""));
                            row["streaming"] = json!(true);
                            return Ok(());
                        }
                    }
                }
                v["type"] = Value::String(format!("{role}_message"));
                v["seq"] = json!(id);
                v["streaming"] = json!(t.ends_with("_delta"));
                self.rows.insert(id, v);
                if t.ends_with("_message") && self.antigravity {
                    self.reconcile_replayed_tail(id, n);
                }
                if t == "assistant_message" && self.antigravity
                    && let Some(event) = self
                        .rows
                        .get(&id)
                        .and_then(|row| row["text"].as_str())
                        .and_then(|text| texo_agent_protocol::antigravity::provider_failure(text, false))
                {
                    self.legacy_antigravity_failure = Some(LegacyAntigravityFailure {
                        row_id: id,
                        message_seq: n,
                        text_key: key,
                        event,
                    });
                }
            }
            // Metadata is independent from the selected history window.
            "session_started"
            | "title"
            | "model_catalog"
            | "model_selected"
            | "model_selection_receipt"
            | "permission_modes"
            | "permission_mode_selected"
            | "configuration_applied"
            | "rate_limit"
            | "context_usage"
            | "tasks_updated"
            | "task_control_storage_error"
            | "task_control_storage_recovered"
            | "task_control_receipt"
            | "model_activity" => {}
            "prompt_rejected" => {
                if let Some(id) = v["request_id"].as_str() {
                    self.requests.insert(id.to_owned(), n);
                    self.rows.insert(n, v);
                }
            }
            _ => {
                if matches!(t.as_str(),"user_message"|"agent_message") {
                    let resume = (t == "agent_message" && v["origin"] == "texo_recovery")
                        .then(|| v["resumes_sequence"].as_u64()).flatten().filter(|start| self.user_turns.contains(start));
                    let start = resume.unwrap_or(n);
                    if resume.is_none() {
                        self.user_turns.insert(n);
                        self.task_metadata.insert(n, self.model_state());
                    }
                    if let Some(id) = v["request_id"].as_str() { self.requests.insert(id.to_owned(), start); }
                }
                self.rows.insert(n, v);
            }
        }
        if self.rewritten_at != rewritten_before
            && !self.replay_items.is_empty()
            && let Some(tail) = pending_tail.as_deref_mut()
        {
            tail.retain(|slot| match slot {
                TailSlot::Parsed(v) => Self::text_key(v).is_none_or(|key| !self.replay_items.contains_key(&key)),
                TailSlot::Raw(raw) => serde_json::from_slice::<Value>(raw)
                    .ok()
                    .and_then(|v| Self::text_key(&v))
                    .is_none_or(|key| !self.replay_items.contains_key(&key)),
            });
        }
        Ok(())
    }

    // Older live hosts and archived journals still send both ACP variants. The
    // selected ID stays usable by the original host; no stored event is edited.
    fn project_minimax_models(&mut self, event: &mut Value) {
        use texo_agent_protocol::minimax_models::model_rows;
        if kind(event) == "model_selected" && event["pending"] == true {
            if let Some(current) = self.state.get("model") {
                event["model"] = current["model"].clone();
                event["effort"] = current["effort"].clone();
            }
            return;
        }
        let Some(profile) = &mut self.legacy_minimax_profile else { return; };
        match kind(event) {
            "model_catalog" => {
                self.legacy_minimax_models = event["models"].as_array().cloned();
                if let Some(raw) = &self.legacy_minimax_models
                    && let Some(rows) = model_rows(raw, self.state.get("model").and_then(|m| m["model"].as_str()), profile.modes()) {
                    event["models"] = Value::Array(rows);
                }
            }
            "model_selected" => {
                if let Some(raw) = &self.legacy_minimax_models
                    && let Some(catalog) = self.state.get_mut("models") {
                    let projected = model_rows(raw, event["model"].as_str(), profile.modes());
                    let visible = projected.as_ref().unwrap_or(raw);
                    if catalog["models"].as_array() != Some(visible) {
                        catalog["models"] = Value::Array(visible.clone());
                        self.rewritten_at = seq(event);
                    }
                }
            }
            _ => {}
        }
    }

    fn prune_observation(&mut self) {
        self.tail.clear();self.text.clear();self.tool_requests.clear();self.active_tools.clear();
        self.replay_tools.clear();self.replay_items.clear();self.replay_cursor=None;
        let start=self.user_turns.last().copied();
        self.user_turns.retain(|n|Some(*n)==start);
        self.requests.retain(|_,n|Some(*n)==start);
        self.task_metadata.retain(|n,_|Some(*n)==start);
        self.rows.retain(|n,e|start.is_some_and(|start|*n>=start) && matches!(kind(e),
            "team_exited"|"wake_deferred"|"wake_unknown"|"user_message"|"agent_message"|"turn_started"|"approval_required"|"user_input_required"|"tool_started"|
            "approval_resolved"|"user_input_resolved"|"turn_completed"|"turn_failed"|"protocol_error"|"turn_cancelled"|"recovery_blocked"));
        // task() uses the first terminal receipt, including a protocol failure;
        // retain it even if later background events arrive for the conversation.
        let terminal=self.rows.iter().find(|(_,e)|matches!(kind(e),"turn_completed"|"turn_failed"|"protocol_error"|"turn_cancelled")).map(|(n,_)|*n);
        if let Some(end)=terminal {self.rows.retain(|n,_|*n<=end);}
        let mut seen=BTreeSet::new();
        let keep=self.rows.iter().rev().filter_map(|(n,e)|seen.insert(kind(e).to_owned()).then_some(*n)).collect::<BTreeSet<_>>();
        self.rows.retain(|n,_|keep.contains(n));
        for e in self.rows.values_mut() {
            if matches!(kind(e),"user_message"|"agent_message") {e.as_object_mut().unwrap().retain(|k,_|matches!(k.as_str(),"type"|"seq"|"request_id"|"timestamp_ms"));}
        }
    }

    fn model_state(&self) -> Value {
        let config = self.state.get("configuration");
        let model = self.state.get("model");
        let latest = if config.map(seq).unwrap_or(0) >= model.map(seq).unwrap_or(0) { config.or(model) } else { model.or(config) };
        json!({
            "model":latest.and_then(|e| e.get("model")),
            "provider":config.and_then(|e| e.get("provider")),
            "base_url":config.and_then(|e| e.get("base_url")),
            "permission_mode":self.state.get("permission").and_then(|e| e.get("mode"))
        })
    }

    fn task(&self, request_id: Option<&str>) -> Value {
        let start = match request_id {
            Some(id) => self.requests.get(id).copied(),
            None => self.user_turns.last().copied(),
        };
        let Some(start) = start else {
            return json!({"status":"not_received","accepted":false,"finished":false,"verified":false});
        };
        let user = &self.rows[&start];
        if kind(user) == "prompt_rejected" {
            return json!({
                "status":"rejected","accepted":false,"finished":true,"verified":false,
                "request_id":user["request_id"],"reason":user["reason"]
            });
        }
        let next_user = self.user_turns.range((std::ops::Bound::Excluded(start), std::ops::Bound::Unbounded)).next().copied();
        let mut status = "accepted";
        let mut answer = String::new();
        let mut answer_truncated = false;
        let mut failure = Value::Null;
        let mut error_code = None;
        let mut retry_at_ms = None;
        let mut needs_follow_up = false;
        let mut last_activity = start;
        let mut turn_started_at = user["timestamp_ms"].as_u64();
        let mut turn_selection = None;
        let mut last_tool_started_at: Option<u64> = None;
        let mut last_tool_seq = 0_u64;
        for (_, event) in self.rows.range(start..next_user.unwrap_or(u64::MAX)) {
            match kind(event) {
                "turn_started" => {
                    status = "running";
                    last_activity = seq(event);
                    if turn_selection.is_none() {
                        turn_selection = event.get("selection");
                    }
                    if turn_started_at.is_none() {
                        turn_started_at = event["timestamp_ms"].as_u64();
                    }
                }
                "assistant_message" => {
                    let text = event["text"].as_str().unwrap_or("");
                    answer_truncated = text.chars().nth(32_000).is_some();
                    answer = text.chars().take(32_000).collect();
                }
                "approval_required" | "user_input_required" | "recovery_blocked" => { status = "waiting"; last_activity = seq(event); }
                "tool_started" => {
                    status = "running";
                    last_activity = seq(event);
                    last_tool_seq = seq(event);
                    if let Some(ts) = event["timestamp_ms"].as_u64() {
                        last_tool_started_at = Some(last_tool_started_at.map_or(ts, |old| old.max(ts)));
                    }
                }
                "approval_resolved" | "user_input_resolved" => { status = "running"; last_activity = seq(event); }
                "turn_completed" => {
                    needs_follow_up = event["needs_follow_up"] == true;
                    status = if event["cancelled"] == true { "cancelled" } else if needs_follow_up { "incomplete" } else { "completed" };
                    break;
                }
                "turn_failed" | "protocol_error" => {
                    status = "failed";
                    failure = event["message"].clone();
                    error_code = event["code"].as_str();
                    retry_at_ms = event["retry_after_seconds"].as_u64()
                        .and_then(|s| s.checked_mul(1000))
                        .and_then(|delay| event["timestamp_ms"].as_u64()?.checked_add(delay));
                    break;
                }
                "turn_cancelled" => { status = "cancelled"; break; }
                _ => {}
            }
        }
        if !matches!(status, "completed" | "incomplete" | "failed" | "cancelled") {
            if next_user.is_some() { status = "superseded"; }
            else if self.state.get("session").is_some_and(|e| seq(e) > last_activity) { status = "interrupted"; }
        }
        let belongs = |e: &&Value| seq(e) >= start && next_user.is_none_or(|end| seq(e) < end);
        let pending: Vec<_> = self.pending.values().filter(belongs).cloned().collect();
        if !pending.is_empty() && !matches!(status, "failed" | "cancelled") { status = "waiting"; }
        let workers = self.state.get("tasks").filter(belongs).and_then(|e| e["tasks"].as_array()).cloned().unwrap_or_default();
        let active_workers = workers.iter().any(|t| matches!(t["state"].as_str(), Some("starting" | "running" | "waiting" | "idle")));
        let session_seq = self.state.get("session").map(seq).unwrap_or(0);
        let active_out_of_turn = next_user.is_none()
            && self.state.get("turn_start").filter(belongs).is_some_and(|t| {
                let start_seq = seq(t);
                start_seq > session_seq
                    && !self.state.get("turn_end").filter(belongs).is_some_and(|e| seq(e) > start_seq)
            });
        let active_background = next_user.is_none()
            && self.state.get("turn_end").filter(belongs).is_some_and(|e| {
                let end_seq = seq(e);
                end_seq > session_seq
                    && !self.state.get("turn_start").filter(belongs).is_some_and(|t| seq(t) > end_seq)
                    && (kind(e) == "background_started"
                        || (kind(e) == "turn_completed" && e["background"] == true))
            });
        if status == "completed" && active_out_of_turn {
            status = "running";
        } else if status == "completed" && (active_workers || active_background) {
            status = "background";
        }
        let mut result = json!({"request_id":user["request_id"],"accepted":true,"sequence":start,
            "status":status,"finished":matches!(status,"completed"|"incomplete"|"failed"|"cancelled"|"interrupted"|"superseded"),
            "verified":false,"needs_follow_up":needs_follow_up,"prompt":user["text"],"answer":answer,"answer_truncated":answer_truncated,"error":failure,
            "pending":pending,"workers":workers,"turn_started_at":turn_started_at,"last_tool_started_at":last_tool_started_at,"last_tool_seq":last_tool_seq});
        if let Some(code) = error_code { result["error_code"] = json!(code); }
        if let Some(time) = retry_at_ms { result["retry_at_ms"] = json!(time); }
        if let Some(selection) = turn_selection {
            result["turn_selection"] = selection.clone();
        }
        if let Some(metadata) = self.task_metadata.get(&start).and_then(Value::as_object) {
            result.as_object_mut().unwrap().extend(metadata.clone());
        }
        result
    }

    ///
    ///
    fn origin(&self, epoch: &str) -> Value {
        let mut selected: Vec<Value> = Vec::new();
        let mut bytes = 0;
        let mut first_turn = false;
        let mut complete = true;
        for (_, row) in self.rows.iter() {
            let boundary = matches!(kind(row), "user_message" | "agent_message");
            if boundary && first_turn {
                break;
            }
            let size = row.to_string().len();
            if !selected.is_empty() && (selected.len() >= PAGE_ROWS || bytes + size > PAGE_BYTES) {
                complete = false;
                break;
            }
            bytes += size;
            selected.push(row.clone());
            if boundary {
                first_turn = true;
            }
        }
        let mut state: Vec<Value> = self.state.values().chain(self.pending.values()).cloned().collect();
        state.sort_by_key(seq);
        json!({"type": "panel_origin", "version": 1, "epoch": epoch, "sequence": self.sequence,
            "before": Value::Null, "upper": selected.last().map(|v| seq(v) + 1).unwrap_or(0),
            "origin_complete": complete, "events": selected, "state": state})
    }

    fn page(&self, epoch: &str, before: Option<u64>) -> Value {
        let end = before.unwrap_or(u64::MAX);
        let turn_limit = if before.is_some() {
            OLDER_PAGE_TURNS
        } else {
            INITIAL_PAGE_TURNS
        };
        let has_user_turns = self.user_turns.range(..end).next_back().is_some();
        let mut selected = Vec::new();
        let mut bytes = 0;
        let mut turns = 0;
        for (_, row) in self.rows.range(..end).rev() {
            // Keep complete conversation turns, including all their tool activity.
            // Row/byte budgets only bound legacy histories with no user anchors.
            let size = if has_user_turns {
                0
            } else {
                row.to_string().len()
            };
            if !selected.is_empty()
                && (if has_user_turns {
                    turns >= turn_limit
                } else {
                    selected.len() >= PAGE_ROWS || bytes + size > PAGE_BYTES
                })
            {
                break;
            }
            bytes += size;
            if matches!(kind(row),"user_message"|"agent_message") {
                turns += 1;
            }
            selected.push(row.clone());
        }
        selected.reverse();
        let first = selected.first().map(seq);
        let cursor = first.filter(|n| self.rows.range(..*n).next().is_some());
        // Complete a tool whose request lies before the page boundary. Do not
        // advance the cursor past that request: older pages still own its turn.
        let calls: Vec<String> = selected
            .iter()
            .filter_map(|v| v["call_id"].as_str().map(str::to_owned))
            .collect();
        let mut included: std::collections::HashSet<u64> = selected.iter().map(seq).collect();
        if let Some(first) = first {
            for call in calls {
                if let Some(request) = self
                    .tool_requests
                    .get(&call)
                    .copied()
                    .filter(|req_seq| *req_seq < first)
                    .and_then(|req_seq| self.rows.get(&req_seq))
                {
                    if included.insert(seq(request)) {
                        selected.push(request.clone());
                    }
                }
            }
        }
        if before.is_none() {
            for event in self.active_tools.values().flatten() {
                if included.insert(seq(event)) {
                    selected.push(event.clone());
                }
            }
        }
        selected.sort_by_key(seq);
        let mut state: Vec<Value> = self
            .state
            .values()
            .chain(self.pending.values())
            .cloned()
            .collect();
        state.sort_by_key(seq);
        json!({"type": if before.is_some() { "panel_history" } else { "panel_snapshot" },
            "version": 1, "epoch": epoch, "sequence": self.sequence, "before": cursor,
            "events": selected, "state": state})
    }
}

struct Journal {
    file_id: (u64, u64),
    offset: u64,
    epoch: String,
    first_hash: String,
    has_first_line: bool,
    checkpoint_offset: u64,
    projection: Projection,
}

#[cfg(test)]
#[test]
fn fork_history_hides_source_selection_errors_even_for_existing_replicas() {
    let temp = tempfile::tempdir().unwrap();
    let dir = temp.path().join("child");
    std::fs::create_dir(&dir).unwrap();
    let path = dir.join("events.jsonl");
    let events = [
        json!({"seq":1,"type":"session_started","session_id":"parent","agent":"claude"}),
        json!({"seq":2,"type":"assistant_message","item":"reply","text":"inherited reply"}),
        json!({"seq":3,"type":"model_selection_error","message":"source failure"}),
        json!({"seq":4,"type":"session_started","session_id":"child","agent":"claude"}),
        json!({"seq":5,"type":"model_selection_error","message":"child failure"}),
        json!({"seq":6,"type":"model_selected","model":"claude-opus-5-5","effort":"xhigh"}),
    ];
    std::fs::write(&path, events.iter().map(|v| format!("{v}\n")).collect::<String>()).unwrap();
    let cache = HistoryCache::default();
    let before = cache.read(&path, None, None, None).unwrap();
    assert!(before["events"].as_array().unwrap().iter().any(|v| seq(v) == 3));

    std::fs::write(dir.join("fork.json"), r#"{"source":"parent"}"#).unwrap();
    let after = cache.read(&path, Some(6), before["epoch"].as_str(), None).unwrap();
    assert_eq!(after["type"], "panel_snapshot");
    assert_ne!(after["epoch"], before["epoch"]);
    assert_eq!(after["sequence"], 6);
    let rows = after["events"].as_array().unwrap();
    assert!(rows.iter().any(|v| seq(v) == 2));
    assert!(!rows.iter().any(|v| seq(v) == 3));
    assert!(rows.iter().any(|v| seq(v) == 5));
    assert!(after["state"].as_array().unwrap().iter().any(|v| seq(v) == 6));
}

impl HistoryCache {
    pub fn reap_idle(&self) -> Result<usize> {
        self.reap_idle_at(std::time::Instant::now())
    }

    fn checkpoint_retired(&self, path: &Path, entry: &CacheEntry) {
        if self.observations {
            return;
        }
        if let Ok(stored) = entry.journal.lock()
            && let Some(journal) = stored.as_ref()
            && journal.offset >= CHECKPOINT_MIN_BYTES
            && journal.offset > journal.checkpoint_offset
        {
            let _ = save_checkpoint(path, journal);
        }
    }

    fn reap_idle_at(&self, now: std::time::Instant) -> Result<usize> {
        let retired: Vec<(PathBuf, CacheEntry)> = {
            let mut cache = self.entries.lock()
                .map_err(|_| anyhow::anyhow!("历史缓存锁失败"))?;
            let expired: Vec<_> = cache.iter().filter(|(_, entry)| {
                now.saturating_duration_since(entry.used) >= CACHE_IDLE_TTL
                    // A reader may still be parsing or producing a response.
                    // Keep that shared journal until its final reader finishes.
                    && Arc::strong_count(&entry.journal) == 1
            }).map(|(path, _)| path.clone()).collect();
            expired.into_iter().filter_map(|path| cache.remove(&path).map(|entry| (path, entry))).collect()
        };
        let count = retired.len();
        for (path, entry) in &retired {
            self.checkpoint_retired(path, entry);
        }
        // A long transcript can be expensive to destroy. Do not block cache
        // lookups for unrelated sessions while its allocations are released.
        drop(retired);
        Ok(count)
    }

    /// Monitoring must not evict UI history or retain transcripts for hundreds
    /// of workers. It folds the same journal/status rules with bounded rows.
    pub fn observations() -> Self { Self {observations:true,..Self::default()} }
    pub fn task(&self, path: &Path, request_id: Option<&str>) -> Result<Value> {
        let journal = self.journal(path)?;
        let journal = journal.lock().map_err(|_| anyhow::anyhow!("history journal lock"))?;
        let j = journal.as_ref().context("missing journal")?;
        let p = &j.projection;
        let mut result = p.task(request_id);
        result["journal_sequence"] = json!(p.sequence);
        result["human_sequence"] = json!(p.human_sequence);
        result["permission_sequence"] = json!(p.confirmed_permission.as_ref().map(seq).unwrap_or(0));
        result["permission_mode_current"] = p.confirmed_permission.as_ref().and_then(|e|e.get("mode")).cloned().unwrap_or(Value::Null);
        result["epoch"] = json!(j.epoch);
        result["cancel_sequence"] = json!(p.state.get("cancel").map(seq).unwrap_or(0));
        result["capabilities"] = p.state.get("session").and_then(|e|e.get("capabilities")).cloned().unwrap_or(json!([]));
        let config = p.state.get("configuration");
        result["provider"] = json!(texo_subscription::configured_provider(
            config.and_then(|e| e["provider"].as_str()), config.and_then(|e| e["base_url"].as_str())));
        result["agent"] = p.state.get("session").and_then(|e|e.get("agent")).cloned().unwrap_or(Value::Null);
        result["quota"] = p.state.get("rate_limit").cloned().unwrap_or(Value::Null);
        Ok(result)
    }

    fn journal(&self, path: &Path) -> Result<Arc<Mutex<Option<Journal>>>> {
        // Only cache lookup is global. Parsing a cold, long session must not
        // hold up live updates on unrelated sessions.
        let (entry, evicted) = {
            let mut cache = self
                .entries
                .lock()
                .map_err(|_| anyhow::anyhow!("历史缓存锁失败"))?;
            let evicted = if cache.len() >= if self.observations {512} else {16} && !cache.contains_key(path) {
                cache
                    .iter()
                    .filter(|(_, entry)| Arc::strong_count(&entry.journal) == 1)
                    .min_by_key(|(_, entry)| entry.used)
                    .map(|(p, _)| p.clone())
                    .and_then(|oldest| cache.remove(&oldest).map(|entry| (oldest, entry)))
            } else {
                None
            };
            let entry = cache.entry(path.into()).or_insert_with(|| CacheEntry {
                journal: Arc::new(Mutex::new(None)),
                used: std::time::Instant::now(),
            });
            entry.used = std::time::Instant::now();
            (entry.journal.clone(), evicted)
        };
        // Persist and drop any evicted transcript outside the global cache lock.
        if let Some((old_path, old_entry)) = evicted {
            self.checkpoint_retired(&old_path, &old_entry);
            drop(old_entry);
        }
        let mut stored = entry
            .lock()
            .map_err(|_| anyhow::anyhow!("会话历史锁失败"))?;
        let mut file = std::fs::File::open(path)
            .with_context(|| format!("读不了会话历史 {}", path.display()))?;
        // Stat under the session lock: a previous reader may have consumed an
        // append while this request waited. A stale length would fake truncation.
        let meta = file.metadata()?;
        let file_id = (meta.dev(), meta.ino());
        let fork = texo_agent_protocol::ForkSelectionHistory::for_journal(path);
        let reset = stored.as_ref().is_none_or(|j| j.file_id != file_id
            || meta.len() < j.offset || j.projection.fork.is_some() != fork.is_some());
        if !reset && stored.as_ref().is_some_and(|j| meta.len() == j.offset) {
            drop(stored);
            return Ok(entry);
        }
        let mut loaded_from_checkpoint = false;
        if reset {
            let force_new = stored.is_some();
            let (epoch, record, has_first_line) = stable_epoch(path, &mut file, &meta, force_new)?;
            let restored = if !force_new && !self.observations && fork.is_none() && has_first_line {
                load_checkpoint(path, &mut file, file_id, &record.first, &epoch, meta.len())
            } else {
                None
            };
            if let Some((offset, projection)) = restored {
                loaded_from_checkpoint = true;
                *stored = Some(Journal {
                    file_id,
                    offset,
                    epoch,
                    first_hash: record.first,
                    has_first_line,
                    checkpoint_offset: offset,
                    projection,
                });
            } else {
                *stored = Some(Journal {
                    file_id,
                    offset: 0,
                    epoch,
                    first_hash: record.first,
                    has_first_line,
                    checkpoint_offset: 0,
                    projection: Projection { fork, ..Projection::default() },
                });
            }
        }
        let journal = stored.as_mut().unwrap();
        let remaining = meta.len().saturating_sub(journal.offset);
        if remaining > 0 {
            file.seek(SeekFrom::Start(journal.offset))?;
            // Freeze the byte boundary. Partial trailing writes stay unread until
            // the next request; cursor and content always describe complete lines.
            let mut reader = std::io::BufReader::with_capacity(
                JOURNAL_BUF_CAPACITY,
                std::io::Read::take(&mut file, remaining),
            );
            let use_buffered_tail = !self.observations && remaining > 64 * 1024;
            let mut pending_tail: VecDeque<TailSlot> = if use_buffered_tail {
                VecDeque::with_capacity(RESUME_EVENTS + 1)
            } else {
                VecDeque::new()
            };
            let mut reusable_raw = Vec::new();
            let mut line = Vec::new();
            loop {
                line.clear();
                if reader.read_until(b'\n', &mut line)? == 0 || !line.ends_with(b"\n") {
                    break;
                }
                if !line.iter().all(u8::is_ascii_whitespace) {
                    if !self.observations && journal.projection.try_apply_delta_line(&line)? {
                        if use_buffered_tail {
                            if pending_tail.len() >= RESUME_EVENTS
                                && let Some(TailSlot::Raw(old)) = pending_tail.pop_front()
                            {
                                reusable_raw = old;
                            }
                            reusable_raw.clear();
                            reusable_raw.extend_from_slice(&line);
                            pending_tail.push_back(TailSlot::Raw(std::mem::take(&mut reusable_raw)));
                        } else {
                            let event: Value = serde_json::from_slice(&line)
                                .context("会话历史包含损坏的事件")?;
                            journal.projection.tail.push_back(event);
                            while journal.projection.tail.len() > RESUME_EVENTS {
                                journal.projection.tail.pop_front();
                            }
                        }
                    } else {
                        let event: Value =
                            serde_json::from_slice(&line).context("会话历史包含损坏的事件")?;
                        if kind(&event) == "session_started" {
                            journal.projection.legacy_minimax_profile = None;
                            if event["agent"] == "minimax" && !event["capabilities"].as_array()
                                .is_some_and(|caps| caps.iter().any(|c| c == "minimax_thinking_options")) {
                                let record = path.with_file_name("minimax.json");
                                if let Some(id) = std::fs::read(record).ok()
                                    .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
                                    .and_then(|v| v["session_id"].as_str().map(str::to_owned)) {
                                    journal.projection.legacy_minimax_profile = Some(Box::new(
                                        texo_agent_protocol::minimax_models::Profile::for_session(&id)));
                                }
                            }
                        }
                        if use_buffered_tail {
                            journal.projection.apply_with_tail(event, Some(&mut pending_tail), false)?;
                        } else {
                            journal.projection.apply_with_tail(event, None, self.observations)?;
                        }
                        if self.observations {
                            journal.projection.prune_observation();
                        }
                    }
                }
                journal.offset += line.len() as u64;
            }
            if use_buffered_tail {
                let filter_replays = journal.projection.antigravity && !journal.projection.replay_items.is_empty();
                for slot in pending_tail {
                    let value = match slot {
                        TailSlot::Parsed(v) => v,
                        TailSlot::Raw(raw) => serde_json::from_slice(&raw)
                            .context("会话历史包含损坏的事件")?,
                    };
                    if filter_replays
                        && Projection::text_key(&value)
                            .is_some_and(|key| journal.projection.replay_items.contains_key(&key))
                    {
                        continue;
                    }
                    journal.projection.tail.push_back(value);
                    while journal.projection.tail.len() > RESUME_EVENTS {
                        journal.projection.tail.pop_front();
                    }
                }
            }
        }
        if !journal.has_first_line && meta.len() > 0 {
            let (first, complete) = first_line_hash(&mut file)?;
            journal.first_hash = first;
            journal.has_first_line = complete;
        }
        // Update the known byte boundary, so truncation during broker downtime
        // cannot accidentally reuse a cursor from the previous journal.
        let record = SavedEpoch {
            device: file_id.0,
            inode: file_id.1,
            first: journal.first_hash.clone(),
            length: meta.len(),
            epoch: journal.epoch.clone(),
        };
        let _ = save_epoch(path, &record);
        if !self.observations
            && journal.offset >= CHECKPOINT_MIN_BYTES
            && (!loaded_from_checkpoint || journal.offset.saturating_sub(journal.checkpoint_offset) >= CHECKPOINT_MIN_BYTES)
            && journal.offset > journal.checkpoint_offset
            && save_checkpoint(path, journal).is_ok()
        {
            journal.checkpoint_offset = journal.offset;
        }
        drop(stored);
        Ok(entry)
    }

    /// Compact metadata from the current runtime generation; never page messages.
    pub fn model_control(&self, path: &Path, operation: Option<&str>, generation: Option<&str>) -> Result<Value> {
        let empty = || json!({"status":"unconfirmed","live":false,"effective":null,"next_turn":null,"catalog":null});
        if !path.exists() {
            return Ok(empty());
        }
        let entry = self.journal(path)?;
        let stored = entry.lock().map_err(|_| anyhow::anyhow!("history journal lock"))?;
        let p = &stored.as_ref().context("missing journal")?.projection;
        let Some(start) = p.state.get("session") else { return Ok(empty()); };
        let in_generation = |key| p.state.get(key).filter(|e| seq(e) > seq(start));
        let supported = start["capabilities"].as_array().is_some_and(|caps|
            caps.iter().any(|c| c == texo_proto::agent_session::MODEL_CONTROL_FEATURE));
        let live = generation.is_some_and(|g| start["journal_generation"] == g)
            && p.session_end <= seq(start);
        let selection = live.then(|| in_generation("model")).flatten();
        let catalog = live.then(|| in_generation("models")).flatten().and_then(|e| e.get("models"));
        let turn = p.state.get("turn_start");
        let active = live && turn.is_some_and(|t| seq(t) > seq(start)
            && p.state.get("turn_end").is_none_or(|end| seq(end) < seq(t)));
        let effective = turn.and_then(|t| t.get("selection")).map(|s| json!({
            "model":s["model"], "effort":s["effort"], "sequence":turn.map(seq), "active":active
        }));
        let receipt = operation.filter(|_| live).and_then(|id| p.tail.iter().rev().find(|e| seq(e) > seq(start)
            && kind(e) == "model_selection_receipt" && e["operation_id"] == id));
        let status = if !supported { "unsupported" }
            else if live && catalog.is_some() && selection.is_some() { "ready" }
            else { "unconfirmed" };
        Ok(json!({
            "status":status,
            "live":live,
            "effective":effective,
            "next_turn":selection.map(|s| json!({"model":s["model"],"effort":s["effort"],"sequence":seq(s)})),
            "catalog":catalog,
            "receipt":receipt.map(|e| json!({"status":e["status"],"reason":e["reason"],"selection":e["selection"],"sequence":seq(e)}))
        }))
    }

    /// Negative delivery receipts are authoritative and survive pagination.
    pub fn delivery(&self, path: &Path, request: &str, after: u64) -> Result<Option<Value>> {
        let entry = self.journal(path)?;
        let stored = entry.lock().map_err(|_| anyhow::anyhow!("history journal lock"))?;
        Ok(stored.as_ref().context("missing journal")?.projection.rows.range(after.saturating_add(1)..)
            .rev().map(|(_,e)|e).find(|e| matches!(kind(e), "wake_deferred" | "wake_unknown" | "team_exited") && e["request_id"] == request).cloned())
    }

    pub fn read(
        &self, path: &Path, after: Option<u64>, epoch: Option<&str>, before: Option<u64>,
    ) -> Result<Value> {
        let entry = self.journal(path)?;
        Self::snapshot(&entry, after, epoch, before, false)
    }

    fn snapshot(
        entry: &Arc<Mutex<Option<Journal>>>, after: Option<u64>, epoch: Option<&str>, before: Option<u64>,
        first: bool,
    ) -> Result<Value> {
        let stored = entry.lock().map_err(|_| anyhow::anyhow!("history journal lock"))?;
        let journal = stored.as_ref().context("missing journal")?;
        let p = &journal.projection;
        // A client may already have cached a cursor newer than every repaired
        // row. Version the derived view, while keeping the raw journal epoch
        // stable, so an upgrade cannot resume the old incorrect projection.
        let mut view_epoch = journal.epoch.clone();
        if p.minimax {
            view_epoch.push_str("-minimax-models-v2");
        }
        if p.antigravity {
            view_epoch.push_str("-ag-replay-v1");
        }
        if p.fork.is_some() {
            view_epoch.push_str("-fork-selection-v1");
        }
        if first {
            return Ok(p.origin(&view_epoch));
        }
        if before.is_none() && epoch == Some(view_epoch.as_str()) {
            if let Some(after) = after.filter(|after| {
                *after <= p.sequence
                    && *after >= p.rewritten_at
                    && p.tail
                        .front()
                        .is_none_or(|v| *after >= seq(v).saturating_sub(1))
            }) {
                let events: Vec<_> = p.tail.iter().filter(|v| seq(v) > after).cloned().collect();
                if serde_json::to_vec(&events)?.len() <= PAGE_BYTES {
                    return Ok(
                        json!({"type":"panel_delta", "version":1, "epoch":view_epoch, "sequence":p.sequence, "events":events}),
                    );
                }
            }
        }
        if before.is_some() && epoch != Some(view_epoch.as_str()) {
            bail!("会话历史已经更新，请重新连接后再加载更早消息");
        }
        Ok(p.page(&view_epoch, before))
    }
}

struct PreparedPayload {
    sequence: u64,
    epoch: String,
    frames: Vec<Vec<u8>>,
}

fn encode_framed(value: &Value) -> Result<Vec<Vec<u8>>> {
    let json = serde_json::to_string(value)?;
    if json.len() <= 64 * 1024 {
        let mut line = Vec::with_capacity(json.len() + 1);
        line.extend_from_slice(json.as_bytes());
        line.push(b'\n');
        return Ok(vec![HostFrame::Output(line).to_bytes()]);
    }
    let chunk_target = 32 * 1024;
    let mut frames = Vec::with_capacity((json.len() / chunk_target) + 3);
    frames.push(HostFrame::Output(b"{\"type\":\"panel_sync_begin\"}\n".to_vec()).to_bytes());
    let mut start = 0;
    while start < json.len() {
        let mut end = (start + chunk_target).min(json.len());
        while end > start && !json.is_char_boundary(end) {
            end -= 1;
        }
        let part = json!({"type":"panel_sync_part", "data": &json[start..end]});
        let mut bytes = serde_json::to_vec(&part)?;
        bytes.push(b'\n');
        frames.push(HostFrame::Output(bytes).to_bytes());
        start = end;
    }
    frames.push(HostFrame::Output(b"{\"type\":\"panel_sync_end\"}\n".to_vec()).to_bytes());
    Ok(frames)
}

async fn read_prepared(
    cache: Arc<HistoryCache>,
    path: PathBuf,
    after: Option<u64>,
    epoch: Option<String>,
    before: Option<u64>,
    first: bool,
) -> Result<(PreparedPayload, Arc<Mutex<Option<Journal>>>)> {
    tokio::task::spawn_blocking(move || {
        let journal = cache.journal(&path)?;
        let value = HistoryCache::snapshot(&journal, after, epoch.as_deref(), before, first)?;
        let sequence = value["sequence"].as_u64().unwrap();
        let epoch = value["epoch"].as_str().unwrap().to_owned();
        let frames = encode_framed(&value)?;
        Ok((PreparedPayload { sequence, epoch, frames }, journal))
    }).await?
}

// One logical snapshot can exceed an attach/relay frame. Chunks are transport
// only: clients publish nothing until the matching end marker arrives.
async fn send<W: tokio::io::AsyncWrite + Unpin>(wr: &mut W, value: &Value) -> Result<()> {
    for frame in encode_framed(value)? {
        wr.write_all(&frame).await?;
    }
    Ok(())
}

async fn write_frames<W: tokio::io::AsyncWrite + Unpin>(wr: &mut W, frames: &[Vec<u8>]) -> Result<()> {
    for frame in frames {
        wr.write_all(frame).await?;
    }
    Ok(())
}

#[derive(serde::Deserialize)]
struct HostSignal<'a> {
    #[serde(default)]
    seq: u64,
    #[serde(rename = "type", default)]
    kind: &'a str,
}

#[cfg(test)]
pub async fn serve(
    cache: Arc<HistoryCache>,
    path: PathBuf,
    client: tokio::net::unix::OwnedReadHalf,
    out: tokio::net::unix::OwnedWriteHalf,
    upstream: UnixStream,
    pending: Vec<u8>,
    after: Option<u64>,
    epoch: Option<String>,
    before: Option<u64>,
) -> Result<()> {
    serve_checked(cache,path,client,out,upstream,pending,after,epoch,before,false,None).await
}

pub async fn serve_checked(
    cache: Arc<HistoryCache>,
    path: PathBuf,
    mut client: tokio::net::unix::OwnedReadHalf,
    mut out: tokio::net::unix::OwnedWriteHalf,
    upstream: UnixStream,
    pending: Vec<u8>,
    after: Option<u64>,
    epoch: Option<String>,
    before: Option<u64>,
    first: bool,
    validate:Option<&(dyn Fn()->Result<()>+Send+Sync)>,
) -> Result<()> {
    let (mut host, mut input) = upstream.into_split();
    let forward = async move {
        if !pending.is_empty() {if let Some(check)=validate{check()?;}input.write_all(&pending).await?;}
        let mut bytes=vec![0;16384];loop{let n=client.read(&mut bytes).await?;if n==0{return anyhow::Ok(());}if let Some(check)=validate{check()?;}input.write_all(&bytes[..n]).await?;}
    };
    let output = async move {
        if let Some(check)=validate{check()?;}
        // Keep the same read model warm while this attach is alive, even if the
        // user/runtime is quiet for longer than the idle cache deadline.
        let (initial, _active_journal) = match read_prepared(cache.clone(), path.clone(), after, epoch, before, first).await {
            Ok(value) => value,
            Err(error) => {
                send(
                    &mut out,
                    &json!({"type":"panel_error", "message":format!("{error:#}")}),
                )
                .await?;
                return Ok(());
            }
        };
        if let Some(check)=validate{check()?;}
        let mut cursor = initial.sequence;
        let mut epoch = initial.epoch;
        write_frames(&mut out, &initial.frames).await?;
        if before.is_some() || first {
            return Ok(());
        }
        let mut frames = Vec::new();
        let mut lines = Vec::new();
        let mut chunk = [0u8; 65536];
        loop {
            let n = host.read(&mut chunk).await?;
            if n == 0 {
                return Ok(());
            }
            frames.extend_from_slice(&chunk[..n]);
            let mut changed = false;
            let mut exited = None;
            let mut frame_pos = 0;
            while let Some((frame, used)) = HostFrame::decode(&frames[frame_pos..])? {
                frame_pos += used;
                match frame {
                    HostFrame::Output(bytes) => {
                        lines.extend_from_slice(&bytes);
                        let mut line_pos = 0;
                        while let Some(rel_end) = lines[line_pos..].iter().position(|c| *c == b'\n') {
                            let end = line_pos + rel_end;
                            let line = &lines[line_pos..=end];
                            line_pos = end + 1;
                            if let Ok(signal) = serde_json::from_slice::<HostSignal<'_>>(line) {
                                if matches!(signal.kind, "runtime_recovery" | "prompt_delivery")
                                    && let Ok(v) = serde_json::from_slice::<Value>(line)
                                {
                                    send(&mut out, &v).await?;
                                }
                                changed |= signal.seq > cursor;
                            }
                        }
                        if line_pos > 0 {
                            lines.drain(..line_pos);
                        }
                    }
                    HostFrame::Exited { code } => {
                        exited = Some(code);
                        changed = true;
                    }
                    _ => {}
                }
            }
            if frame_pos > 0 {
                frames.drain(..frame_pos);
            }
            if changed {
                if let Some(check)=validate{check()?;}
                let (next, _journal) = read_prepared(
                    cache.clone(),
                    path.clone(),
                    Some(cursor),
                    Some(epoch.clone()),
                    None,
                    false,
                )
                .await?;
                if let Some(check)=validate{check()?;}
                cursor = next.sequence;
                epoch = next.epoch;
                write_frames(&mut out, &next.frames).await?;
            }
            if let Some(code) = exited {
                out.write_all(&HostFrame::Exited { code }.to_bytes())
                    .await?;
                return Ok(());
            }
        }
    };
    tokio::select! { result = forward => result, result = output => result }
}

#[cfg(test)]
mod tests {
    #[test]
    fn legacy_minimax_history_upgrades_epoch_and_preserves_unverified_wire_options() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.jsonl");
        let cache = HistoryCache::default();
        append(&path, json!({"type":"session_started","agent":"minimax","seq":1}));
        append(&path, json!({"type":"model_catalog","seq":2,"models":[
            {"id":"m:minimax:M4:v:","name":"M4"}, {"id":"m:minimax:M4:v:thinking","name":"M4 · thinking"},
            {"id":"m:minimax:M3:v:","name":"M3"}, {"id":"m:minimax:M3:v:thinking","name":"M3 · thinking"}]}));
        append(&path, json!({"type":"model_selected","seq":3,"model":"m:minimax:M4:v:thinking"}));
        let first = cache.read(&path, None, None, None).unwrap();
        let epoch = first["epoch"].as_str().unwrap();
        let old_epoch = epoch.strip_suffix("-minimax-models-v2").unwrap();
        let upgraded = cache.read(&path, Some(3), Some(old_epoch), None).unwrap();
        assert_eq!(upgraded["type"], "panel_snapshot");
        let find = |snapshot: &Value, kind: &str| snapshot["state"].as_array().unwrap()
            .iter().find(|event| event["type"] == kind).unwrap().clone();
        let menu = find(&upgraded, "model_catalog");
        // No verified MCode profile for this journal: preserve both real actions.
        assert_eq!(menu["models"].as_array().unwrap().len(), 4);
        assert_eq!(menu["models"][1]["id"], find(&upgraded, "model_selected")["model"]);
        append(&path, json!({"type":"model_selected","seq":4,"model":"m:minimax:M3:v:"}));
        let updated = cache.read(&path, None, None, None).unwrap();
        assert_eq!(find(&updated, "model_catalog")["models"][2]["id"], find(&updated, "model_selected")["model"]);
    }

    fn replay_fixture(agent: &str) -> Vec<Value> {
        [
            json!({"type":"session_started","agent":agent}),
            json!({"type":"user_message","text":"original"}),
            json!({"type":"turn_started"}),
            json!({"type":"reasoning_delta","item":"old-thought","text":"Inspect "}),
            json!({"type":"reasoning_message","item":"old-thought","text":"Inspect code"}),
            json!({"type":"tool_requested","call_id":"read-1","name":"read","summary":"/src/main.rs"}),
            json!({"type":"tool_completed","call_id":"read-1","success":true}),
            json!({"type":"reasoning_message","item":"old-next","text":"Run checks"}),
            json!({"type":"tool_requested","call_id":"test-1","name":"execute","summary":"cargo test"}),
            json!({"type":"tool_completed","call_id":"test-1","success":false}),
            json!({"type":"assistant_message","item":"old-answer","text":"Checks failed"}),
            json!({"type":"turn_completed"}),
            json!({"type":"session_started","agent":agent}),
            json!({"type":"user_message","text":"continue"}),
            json!({"type":"turn_started"}),
            json!({"type":"reasoning_delta","item":"replay-thought","text":"Inspect "}),
            json!({"type":"reasoning_message","item":"replay-thought","text":"Inspect code"}),
            json!({"type":"tool_requested","call_id":"read-1","name":"read","summary":"/src/main.rs"}),
            json!({"type":"tool_completed","call_id":"read-1","success":true}),
            json!({"type":"reasoning_message","item":"replay-next","text":"Run checks"}),
            json!({"type":"tool_requested","call_id":"test-1","name":"execute","summary":"cargo test"}),
            json!({"type":"tool_completed","call_id":"test-1","success":false}),
            json!({"type":"assistant_delta","item":"replay-answer","text":"Checks "}),
            json!({"type":"assistant_message","item":"replay-answer","text":"Checks failed"}),
            json!({"type":"reasoning_message","item":"fresh-thought","text":"Inspect code"}),
            json!({"type":"tool_requested","call_id":"read-2","name":"read","summary":"/src/main.rs"}),
            json!({"type":"tool_completed","call_id":"read-2","success":true}),
            json!({"type":"assistant_message","item":"fresh-answer","text":"Fixed"}),
            json!({"type":"turn_completed"}),
        ].into_iter().enumerate().map(|(i, mut e)| { e["seq"] = json!(i + 1); e }).collect()
    }

    #[test]
    fn antigravity_replayed_text_requires_tool_identity_and_exact_content() {
        let events = replay_fixture("antigravity");
        let mut p = Projection::default();
        for e in &events { p.apply(e.clone()).unwrap(); }
        let text: Vec<_> = p.rows.values().filter(|v| Projection::plain_text(v))
            .map(|v| v["item"].as_str().unwrap()).collect();
        assert_eq!(text, ["old-thought", "old-next", "old-answer", "fresh-thought", "fresh-answer"]);
        assert_eq!(p.sequence, events.len() as u64);
        assert_eq!(p.task(None)["answer"], "Fixed");
        assert!(p.rows.values().any(|v| kind(v) == "tool_completed" && v["success"] == false));
        assert!(p.tail.iter().all(|v| !v["item"].as_str().unwrap_or("").starts_with("replay-")));
        // A late completion for the removed item must not restore its old text.
        p.apply(json!({"type":"reasoning_message","seq":30,"item":"replay-thought","text":"Inspect code"})).unwrap();
        assert!(!p.rows.contains_key(&30));
        assert_eq!(p.sequence, 30);
        p.apply(json!({"type":"reasoning_message","seq":31,"item":"replay-thought","text":"New corrected observation"})).unwrap();
        assert_eq!(p.rows[&16]["text"], "New corrected observation");
        assert_eq!(p.rows[&4]["text"], "Inspect code", "original source text is intact");

        for agent in ["opencode", "claude", "codex"] {
            let mut other = Projection::default();
            for e in replay_fixture(agent) { other.apply(e).unwrap(); }
            assert_eq!(other.rewritten_at, 0, "{agent} is unchanged");
            assert!(other.rows.values().any(|v| v["item"] == "replay-thought"));
        }
        for field in ["call_id", "name", "summary"] {
            let mut different = Projection::default();
            for mut e in events.clone() {
                if seq(&e) == 18 { e[field] = json!("different"); }
                different.apply(e).unwrap();
            }
            assert!(different.rows.values().any(|v| v["item"] == "replay-thought"), "changed {field}");
        }
        for change in ["text", "files"] {
            let mut different = Projection::default();
            for mut e in events.clone() {
                if seq(&e) == 17 {
                    e[change] = if change == "text" { json!("A new observation") }
                        else { json!([{"id":"new-file"}]) };
                }
                different.apply(e).unwrap();
            }
            assert!(different.rows.values().any(|v| v["item"] == "replay-thought"), "changed {change}");
        }
    }

    #[test]
    fn antigravity_replay_replaces_live_rows_and_preserves_raw_journal() {
        use std::io::Write;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.jsonl");
        let events = replay_fixture("antigravity");
        let mut file = std::fs::File::create(&path).unwrap();
        for e in &events[..17] { writeln!(file, "{e}").unwrap(); }
        let cache = HistoryCache::default();
        let initial = cache.read(&path, None, None, None).unwrap();
        assert!(initial["events"].as_array().unwrap().iter().any(|v| v["item"] == "replay-thought"));
        for e in &events[17..] { writeln!(file, "{e}").unwrap(); }
        let raw = std::fs::read(&path).unwrap();
        let next = cache.read(&path, Some(17), initial["epoch"].as_str(), None).unwrap();
        assert_eq!(next["type"], "panel_snapshot", "append-only deltas cannot retract displayed rows");
        assert!(!next["events"].as_array().unwrap().iter().any(|v| v["item"] == "replay-thought"));
        assert_eq!(std::fs::read(&path).unwrap(), raw);
        let reloaded = HistoryCache::default().read(&path, None, None, None).unwrap();
        assert_eq!(next, reloaded);
        let caught_up = cache.read(&path, Some(events.len() as u64), next["epoch"].as_str(), None).unwrap();
        assert_eq!(caught_up["type"], "panel_delta");
        assert_eq!(caught_up["events"], json!([]));
        let legacy_epoch = next["epoch"].as_str().unwrap().strip_suffix("-ag-replay-v1").unwrap();
        let upgraded = cache.read(&path, Some(events.len() as u64), Some(legacy_epoch), None).unwrap();
        assert_eq!(upgraded["type"], "panel_snapshot", "old fully caught-up clients still need repair");
    }

    #[test]
    #[ignore = "optional private journal replay; set TEXO_REPLAY_LOG and TEXO_REPLAY_PROJECTION"]
    fn antigravity_recorded_replay() {
        let path = std::path::PathBuf::from(std::env::var_os("TEXO_REPLAY_LOG").unwrap());
        let raw = std::fs::read_to_string(path).unwrap();
        let mut p = Projection::default();
        let mut input_text = 0;
        for line in raw.lines() {
            let e: Value = serde_json::from_str(line).unwrap();
            if kind(&e).ends_with("_message") && Projection::text_key(&e).is_some() { input_text += 1; }
            p.apply(e).unwrap();
        }
        let output_text = p.rows.values().filter(|v| Projection::plain_text(v)).count();
        println!("text completions {input_text}; projected text rows {output_text}; replayed items {}", p.replay_items.len());
        assert!(!p.replay_items.is_empty());
        let out = std::path::PathBuf::from(std::env::var_os("TEXO_REPLAY_PROJECTION").unwrap());
        std::fs::write(out, serde_json::to_vec(&p.rows.values().collect::<Vec<_>>()).unwrap()).unwrap();
    }

    #[test]
    fn recovery_keeps_the_original_request_running_and_returns_its_final_result() {
        let mut p = Projection::default();
        for e in [json!({"seq":1,"type":"user_message","request_id":"original","text":"original goal"}),
            json!({"seq":2,"type":"turn_started"}), json!({"seq":3,"type":"session_started"}),
            json!({"seq":4,"type":"recovery_attempted"}),
            json!({"seq":5,"type":"agent_message","origin":"texo_recovery","request_id":"recovery-1","resumes_sequence":1,"text":"continue"}),
            json!({"seq":6,"type":"turn_started"})] { p.apply(e).unwrap(); }
        assert_eq!(p.task(Some("original"))["status"], "running");
        assert_eq!(p.task(Some("original"))["prompt"], "original goal");
        assert_eq!(p.user_turns.len(), 1);
        p.apply(json!({"seq":7,"type":"assistant_message","text":"finished result"})).unwrap();
        p.apply(json!({"seq":8,"type":"turn_completed"})).unwrap();
        assert_eq!(p.task(Some("original"))["status"], "completed");
        assert_eq!(p.task(Some("original"))["answer"], "finished result");
    }
    #[tokio::test]
    async fn broker_forwards_live_recovery_and_delivery_controls_without_journal_sequences() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let dir = tempfile::tempdir().unwrap(); let path = dir.path().join("events.jsonl");
        std::fs::write(&path, "{\"type\":\"session_started\",\"seq\":1}\n").unwrap();
        let (mut client, broker) = tokio::net::UnixStream::pair().unwrap();
        let (upstream, mut host) = tokio::net::UnixStream::pair().unwrap();
        let (read, write) = broker.into_split();
        let serving = tokio::spawn(serve(std::sync::Arc::new(HistoryCache::default()), path,
            read, write, upstream, Vec::new(), None, None, None));
        for control in [json!({"type":"runtime_recovery","serial":1,"phase":"retrying"}),
            json!({"type":"prompt_delivery","request_id":"original","status":"unknown"})] {
            host.write_all(&HostFrame::Output(format!("{control}\n").into_bytes()).to_bytes()).await.unwrap();
        }
        let mut pending = Vec::new(); let mut controls = Vec::new();
        tokio::time::timeout(std::time::Duration::from_secs(2), async {
            let mut bytes = [0; 8192];
            while controls.len() < 2 {
                let n = client.read(&mut bytes).await.unwrap(); assert!(n > 0); pending.extend_from_slice(&bytes[..n]);
                while let Some((frame, used)) = HostFrame::decode(&pending).unwrap() {
                    pending.drain(..used);
                    if let HostFrame::Output(bytes) = frame {
                        let v: Value = serde_json::from_slice(&bytes).unwrap();
                        if matches!(kind(&v), "runtime_recovery" | "prompt_delivery") { controls.push(v); }
                    }
                }
            }
        }).await.unwrap();
        assert_eq!(controls[0]["phase"], "retrying");
        assert_eq!(controls[1]["request_id"], "original");
        serving.abort(); let _ = serving.await;
    }
    #[test]
    fn delegated_requests_keep_distinct_results_beyond_the_visible_page() {
        let mut p = Projection::default();
        for i in 0..30u64 {
            let n = i * 4;
            p.apply(json!({"seq":n+1,"type":"user_message","request_id":format!("task-{i}"),"text":"work"})).unwrap();
            p.apply(json!({"seq":n+2,"type":"turn_started"})).unwrap();
            p.apply(json!({"seq":n+3,"type":"assistant_message","text":format!("answer-{i}")})).unwrap();
            p.apply(json!({"seq":n+4,"type":"turn_completed"})).unwrap();
        }
        let result = p.task(Some("task-0"));
        assert_eq!(result["answer"], "answer-0");
        assert_eq!(result["status"], "completed");
        assert_eq!(result["verified"], false);
        assert_eq!(p.task(Some("missing"))["accepted"], false);
    }

    #[test]
    fn later_task_model_workers_and_questions_do_not_change_an_earlier_result() {
        let mut p = Projection::default();
        for event in [
            json!({"seq":1,"type":"configuration_applied","model":"first","provider":"fixture","base_url":"http://first"}),
            json!({"seq":2,"type":"user_message","request_id":"one"}),
            json!({"seq":3,"type":"assistant_message","text":"first answer"}),
            json!({"seq":4,"type":"turn_completed"}),
            json!({"seq":5,"type":"model_selected","model":"second"}),
            json!({"seq":6,"type":"user_message","request_id":"two"}),
            json!({"seq":7,"type":"tasks_updated","tasks":[{"id":"worker","state":"running"}]}),
            json!({"seq":8,"type":"user_input_required","request_id":"question","delivery":"async"}),
        ] { p.apply(event).unwrap(); }
        let first = p.task(Some("one"));
        assert_eq!(first["status"], "completed");
        assert_eq!(first["model"], "first");
        assert_eq!(first["answer"], "first answer");
        assert!(first["pending"].as_array().unwrap().is_empty());
        assert!(first["workers"].as_array().unwrap().is_empty());
        let second = p.task(Some("two"));
        assert_eq!(second["model"], "second");
        assert_eq!(second["status"], "waiting");
        assert_eq!(second["workers"][0]["id"], "worker");
        p.apply(json!({"seq":9,"type":"configuration_applied","model":"third","provider":"other","base_url":"http://third"})).unwrap();
        p.apply(json!({"seq":10,"type":"user_message","request_id":"three"})).unwrap();
        assert_eq!(p.task(Some("three"))["model"], "third");
        assert_eq!(p.task(Some("one"))["provider"], "fixture");
    }

    #[test]
    fn delegated_unicode_answers_report_truncation_explicitly() {
        let mut p = Projection::default();
        p.apply(json!({"seq":1,"type":"user_message","request_id":"task","text":"work"})).unwrap();
        p.apply(json!({"seq":2,"type":"assistant_message","text":"字".repeat(32_001)})).unwrap();
        p.apply(json!({"seq":3,"type":"turn_completed"})).unwrap();
        let result = p.task(Some("task"));
        assert_eq!(result["answer"].as_str().unwrap().chars().count(), 32_000);
        assert_eq!(result["answer_truncated"], true);
        assert_eq!(result["prompt"], "work");
    }

    #[test]
    fn cancellation_with_unfinished_tool_has_no_pending_user_action() {
        let mut p = Projection::default();
        for event in [
            json!({"seq":1,"type":"user_message","request_id":"one"}),
            json!({"seq":2,"type":"turn_started"}),
            json!({"seq":3,"type":"tool_requested","call_id":"old","name":"shell"}),
            json!({"seq":4,"type":"tool_started","call_id":"old"}),
            json!({"seq":5,"type":"user_message","request_id":"steer"}),
            json!({"seq":6,"type":"turn_cancelled"}),
        ] {
            p.apply(event).unwrap();
        }
        let result = p.task(Some("steer"));
        assert_eq!(result["status"], "cancelled");
        assert_eq!(result["finished"], true);
        assert_eq!(result["pending"], json!([]));
        assert_eq!(result["needs_follow_up"], false);
    }

    #[test]
    fn delegated_partial_interrupted_and_superseded_work_is_never_success() {
        let mut p = Projection::default();
        p.apply(json!({"seq":1,"type":"user_message","request_id":"one"})).unwrap();
        p.apply(json!({"seq":2,"type":"turn_started"})).unwrap();
        p.apply(json!({"seq":3,"type":"turn_completed","needs_follow_up":true})).unwrap();
        assert_eq!(p.task(Some("one"))["status"], "incomplete");
        p.apply(json!({"seq":4,"type":"user_message","request_id":"two"})).unwrap();
        p.apply(json!({"seq":5,"type":"session_started"})).unwrap();
        assert_eq!(p.task(Some("two"))["status"], "interrupted");
        p.apply(json!({"seq":6,"type":"user_message","request_id":"three"})).unwrap();
        assert_eq!(p.task(Some("two"))["status"], "superseded");
        assert_eq!(p.task(Some("three"))["status"], "accepted");
    }

    #[test]
    fn latest_tasks_survive_pagination_and_empty_snapshots_clear_them() {
        let mut p = Projection::default();
        p.apply(json!({"type":"tasks_updated","seq":1,"tasks":[{"id":"worker","state":"running"}]})).unwrap();
        for seq in 2..350 { p.apply(json!({"type":"notice","seq":seq,"message":"later work"})).unwrap(); }
        let snapshot = p.page("epoch", None);
        assert!(snapshot["events"].as_array().unwrap().iter().all(|e| e["type"] != "tasks_updated"));
        assert!(snapshot["state"].as_array().unwrap().iter().any(|e| e["tasks"][0]["id"] == "worker"));
        p.apply(json!({"type":"tasks_updated","seq":350,"tasks":[]})).unwrap();
        assert_eq!(p.state["tasks"]["tasks"], json!([]));
        p.apply(json!({"type":"session_started","seq":351})).unwrap();
        assert!(!p.state.contains_key("tasks"));
    }

    #[test]
    fn snapshots_keep_unanswered_async_questions_outside_the_history_page() {
        let mut p = Projection::default();
        for event in [
            json!({"type":"session_started","seq":1}),
            json!({"type":"user_input_required","seq":2,"request_id":"one","delivery":"async"}),
            json!({"type":"user_input_required","seq":3,"request_id":"two","delivery":"async"}),
            json!({"type":"user_input_required","seq":4,"request_id":"blocking"}),
            json!({"type":"turn_completed","seq":5}),
            json!({"type":"user_input_resolved","seq":6,"request_id":"one","delivery":"async"}),
        ] { p.apply(event).unwrap(); }
        for seq in 7..350 { p.apply(json!({"type":"notice","seq":seq,"message":"later work"})).unwrap(); }
        let snapshot = p.page("epoch", None);
        assert!(snapshot["events"].as_array().unwrap().iter().all(|e| e["request_id"] != "two"));
        let inputs: Vec<&Value> = snapshot["state"].as_array().unwrap().iter().filter(|e| e["type"] == "user_input_required").collect();
        assert_eq!(inputs.len(), 1);
        assert_eq!(inputs[0]["request_id"], "two");
        p.apply(json!({"type":"turn_cancelled","seq":350})).unwrap();
        assert_eq!(p.pending.len(), 1);
        p.apply(json!({"type":"session_started","seq":351})).unwrap();
        assert!(p.pending.is_empty());
    }

    #[test]
    fn task_control_receipts_are_state_outside_history_page_and_keep_original_epoch() {
        let mut p=Projection::default();
        let request=json!({"request_id":"original","runtime_epoch":"runtime-a","origin":{"window":"w","source":"local/s","created":"1"},"task_id":"worker","task_instance":"i","task_generation":1,"action":"task_stop"});
        p.apply(json!({"type":"task_control_receipt","seq":1,"request":request,"phase":"admitted"})).unwrap();
        for n in 2..400 {p.apply(json!({"type":"notice","seq":n,"message":"ordinary history"})).unwrap();}
        p.apply(json!({"type":"session_started","seq":400,"runtime_epoch":"runtime-b"})).unwrap();
        let state=p.state.get("task_control/runtime-a/original").unwrap();assert_eq!(state["request"]["runtime_epoch"],"runtime-a");assert_eq!(state["phase"],"admitted");
        assert!(p.rows.values().all(|e|e["type"]!="task_control_receipt"));
        p.apply(json!({"type":"task_control_receipt","seq":401,"request":request,"phase":"confirmed"})).unwrap();assert_eq!(p.state["task_control/runtime-a/original"]["phase"],"confirmed");
    }

    #[test]
    fn progress_is_bounded_state_and_does_not_survive_turn_end() {
        let mut p = super::Projection::default();
        for seq in 1..=1200 {
            p.apply(serde_json::json!({"type":"model_activity","seq":seq,"phase":"reasoning"})).unwrap();
        }
        assert!(p.rows.is_empty());
        assert_eq!(p.state["model_activity"]["seq"], 1200);
        p.apply(serde_json::json!({"type":"turn_cancelled","seq":1201})).unwrap();
        assert!(!p.state.contains_key("model_activity"));
    }

    #[test]
    fn legacy_antigravity_quota_matches_current_failure_for_the_original_request() {
        let cases = [
            (
                "\n⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 56h40m9s.\n",
                204009_u64,
            ),
            (
                "\n⚠ Third-party quota reached. Please switch to Gemini models or upgrade your subscription to increase your limits. Resets in 3h21m19s.\n",
                12079_u64,
            ),
        ];
        for (notice, retry_after) in cases {
            for legacy in [true, false] {
                for observe in [true, false] {
                    let mut p = Projection::default();
                    let terminal = if legacy {
                        json!({"type":"turn_completed","background":true})
                    } else {
                        json!({"type":"turn_failed","code":"quota_exhausted","retry_after_seconds":retry_after,"message":notice.trim()})
                    };
                    for (seq, mut event) in [
                        json!({"type":"session_started","agent":"antigravity"}),
                        json!({"type":"user_message","request_id":"repair"}),
                        json!({"type":"assistant_message","text":notice}),
                        terminal,
                    ].into_iter().enumerate() {
                        event["seq"] = json!(seq + 1);
                        event["timestamp_ms"] = json!(1000);
                        p.apply(event).unwrap();
                        if observe { p.prune_observation(); }
                    }
                    let task = p.task(Some("repair"));
                    assert_eq!(task["status"], "failed");
                    assert_eq!(task["finished"], true);
                    assert_eq!(task["error_code"], "quota_exhausted");
                    assert_eq!(task["retry_at_ms"], 1000 + retry_after * 1000);
                    assert_eq!(task["answer"], "");
                    let snap = p.page("e", None);
                    assert!(!snap["events"].as_array().unwrap().iter().any(|e| kind(e) == "assistant_message" && e["text"].as_str().unwrap_or("").contains("⚠")));
                    p.apply(json!({"type":"user_message","request_id":"next","seq":5})).unwrap();
                    assert!(p.task(Some("next")).get("error_code").is_none());
                }
            }
        }
    }

    #[test]
    fn legacy_antigravity_network_notice_projects_to_transient_turn_failed_without_stray_assistant_row() {
        let notice = "\n⚠ There was a network issue connecting to the server, please try again.\n";
        let mut p = Projection::default();
        for (seq, mut event) in [
            json!({"type":"session_started","agent":"antigravity"}),
            json!({"type":"user_message","request_id":"net-1","text":"hi"}),
            json!({"type":"assistant_delta","item":"oc-1-0","text":"\n⚠ There was a network "}),
            json!({"type":"assistant_delta","item":"oc-1-0","text":"issue connecting to the server, please try again.\n"}),
            json!({"type":"assistant_message","item":"oc-1-0","text":notice}),
            json!({"type":"tool_completed","call_id":"t-1","name":"shell","success":true,"output":"ok"}),
            json!({"type":"tasks_updated","tasks":[]}),
            json!({"type":"turn_completed","background":true}),
        ].into_iter().enumerate() {
            event["seq"] = json!(seq + 1);
            event["timestamp_ms"] = json!(1000);
            p.apply(event).unwrap();
        }

        let snap = p.page("epoch", None);
        let events = snap["events"].as_array().unwrap();
        assert!(!events.iter().any(|e| matches!(kind(e), "assistant_delta" | "assistant_message")));
        assert!(!p.tail.iter().any(|e| matches!(kind(e), "assistant_delta" | "assistant_message")));
        let failed = events.iter().find(|e| kind(e) == "turn_failed").unwrap();
        assert_eq!(failed["code"], "network_error");
        assert_eq!(failed["reason"], "transient_error");
        assert_eq!(failed["message"], "There was a network issue connecting to the server, please try again.");
        assert!(failed.get("background").is_none());

        let task = p.task(Some("net-1"));
        assert_eq!(task["status"], "failed");
        assert_eq!(task["finished"], true);
        assert_eq!(task["error_code"], "network_error");
        assert_eq!(task["answer"], "");
    }

    #[test]
    fn background_clear_replaces_the_turn_end_in_snapshots() {
        let mut p = super::Projection::default();
        p.apply(json!({"type":"user_message","seq":1,"request_id":"r1","text":"run"})).unwrap();
        p.apply(json!({"type":"turn_started","seq":2})).unwrap();
        p.apply(json!({"type":"turn_completed","seq":3,"background":true})).unwrap();
        assert_eq!(p.task(None)["status"], "background");
        p.apply(json!({"type":"background_cleared","seq":4})).unwrap();
        assert_eq!(p.task(None)["status"], "completed");
        p.apply(json!({"type":"background_started","seq":5})).unwrap();
        assert_eq!(p.task(None)["status"], "background");
        p.apply(json!({"type":"turn_started","seq":6})).unwrap();
        assert_eq!(p.task(None)["status"], "running");
        p.apply(json!({"type":"turn_completed","seq":7})).unwrap();
        assert_eq!(p.task(None)["status"], "completed");
        p.apply(json!({"type":"background_cleared","seq":8})).unwrap();
        let snapshot = p.page("epoch", None);
        let turn_end = snapshot["state"].as_array().unwrap().iter()
            .filter(|event| matches!(event["type"].as_str(), Some("turn_completed" | "background_started" | "background_cleared")))
            .collect::<Vec<_>>();
        assert_eq!(turn_end.len(), 1);
        assert_eq!(turn_end[0]["type"], "background_cleared");
    }

    use super::*;
    use std::io::Write;

    fn append(path: &Path, value: Value) {
        writeln!(
            std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(path)
                .unwrap(),
            "{value}"
        )
        .unwrap();
    }
    fn setup() -> (tempfile::TempDir, PathBuf, HistoryCache) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.jsonl");
        std::fs::write(&path, "").unwrap();
        (dir, path, HistoryCache::default())
    }

    #[test]
    fn idle_eviction_preserves_history_pending_requests_and_resume_cursor() {
        let (_dir, path, cache) = setup();
        append(&path, json!({"seq":1,"type":"user_message","request_id":"task","text":"original goal"}));
        append(&path, json!({"seq":2,"type":"turn_started"}));
        append(&path, json!({"seq":3,"type":"assistant_message","text":"original answer"}));
        append(&path, json!({"seq":4,"type":"approval_required","approval_id":"approval","request_id":"tool"}));
        let snapshot = cache.read(&path, None, None, None).unwrap();
        let task = cache.task(&path, Some("task")).unwrap();
        let epoch = snapshot["epoch"].as_str().unwrap();
        let journal_bytes = std::fs::read(&path).unwrap();
        let epoch_bytes = std::fs::read(path.with_extension("panel-epoch.json")).unwrap();
        let journal = Arc::downgrade(&cache.journal(&path).unwrap());
        assert_eq!(cache.reap_idle_at(std::time::Instant::now() + CACHE_IDLE_TTL).unwrap(), 1);
        assert!(journal.upgrade().is_none(), "retired allocations must actually be released");
        assert_eq!(std::fs::read(&path).unwrap(), journal_bytes);
        assert_eq!(std::fs::read(path.with_extension("panel-epoch.json")).unwrap(), epoch_bytes);
        assert_eq!(cache.read(&path, None, None, None).unwrap(), snapshot);
        assert_eq!(cache.task(&path, Some("task")).unwrap(), task);
        let resumed = cache.read(&path, Some(2), Some(epoch), None).unwrap();
        assert_eq!(resumed["type"], "panel_delta");
        assert_eq!(resumed["epoch"], snapshot["epoch"]);
        assert_eq!(resumed["events"].as_array().unwrap().iter().map(seq).collect::<Vec<_>>(), [3, 4]);
        append(&path, json!({"seq":5,"type":"approval_resolved","approval_id":"approval","request_id":"tool"}));
        let next = cache.read(&path, Some(4), Some(epoch), None).unwrap();
        assert_eq!(next["events"].as_array().unwrap().iter().map(seq).collect::<Vec<_>>(), [5]);
    }

    #[test]
    fn idle_eviction_skips_recent_and_in_flight_journals() {
        for cache in [HistoryCache::default(), HistoryCache::observations()] {
            let dir = tempfile::tempdir().unwrap();
            let paths: Vec<_> = (0..3).map(|n| dir.path().join(format!("{n}.jsonl"))).collect();
            for path in &paths {
                std::fs::write(path, "").unwrap();
                cache.task(path, None).unwrap();
            }
            let pinned = cache.journal(&paths[0]).unwrap();
            let now = std::time::Instant::now();
            {
                let mut entries = cache.entries.lock().unwrap();
                for path in &paths[..2] { entries.get_mut(path).unwrap().used = now - CACHE_IDLE_TTL; }
                entries.get_mut(&paths[2]).unwrap().used = now;
            }
            assert_eq!(cache.reap_idle_at(now).unwrap(), 1);
            {
                let entries = cache.entries.lock().unwrap();
                assert!(entries.contains_key(&paths[0]), "an in-flight reader owns this journal");
                assert!(entries.contains_key(&paths[2]), "recently used journals stay warm");
            }
            drop(pinned);
            assert_eq!(cache.reap_idle_at(now).unwrap(), 1);
            assert_eq!(cache.reap_idle_at(now).unwrap(), 0);
            assert_eq!(cache.entries.lock().unwrap().len(), 1);
        }
    }

    #[tokio::test]
    async fn forty_live_attaches_stay_warm_until_their_connections_close() {
        let dir = tempfile::tempdir().unwrap();
        let cache = Arc::new(HistoryCache::default());
        let mut connections = Vec::new();
        let mut journals = Vec::new();
        for n in 0..40 {
            let path = dir.path().join(format!("{n}.jsonl"));
            std::fs::write(&path, "").unwrap();
            append(&path, json!({"seq":1,"type":"user_message","text":"original history"}));
            let (mut client, broker) = UnixStream::pair().unwrap();
            let (upstream, host) = UnixStream::pair().unwrap();
            let (read, write) = broker.into_split();
            let serving = tokio::spawn(serve(cache.clone(), path.clone(), read, write, upstream, Vec::new(), None, None, None));
            tokio::time::timeout(std::time::Duration::from_secs(2), async {
                let mut header = [0; 5];
                client.read_exact(&mut header).await.unwrap();
                let len = u32::from_be_bytes(header[1..5].try_into().unwrap()) as usize;
                let mut body = vec![0; len];
                client.read_exact(&mut body).await.unwrap();
                assert_eq!(serde_json::from_slice::<Value>(&body).unwrap()["type"], "panel_snapshot");
            }).await.unwrap();
            journals.push(Arc::downgrade(&cache.entries.lock().unwrap()[&path].journal));
            connections.push((client, host, serving));
        }
        assert_eq!(cache.entries.lock().unwrap().len(), 40, "count pressure must not evict live read models");
        let expired = std::time::Instant::now() + CACHE_IDLE_TTL;
        assert_eq!(cache.reap_idle_at(expired).unwrap(), 0);
        for (client, host, serving) in connections {
            drop(client);
            drop(host);
            tokio::time::timeout(std::time::Duration::from_secs(2), serving).await.unwrap().unwrap().unwrap();
        }
        assert_eq!(cache.reap_idle_at(expired).unwrap(), 40);
        assert!(journals.iter().all(|journal| journal.upgrade().is_none()));
    }

    #[test]
    fn idle_eviction_releases_sixteen_large_transcripts() {
        let dir = tempfile::tempdir().unwrap();
        let cache = HistoryCache::default();
        let text = "x".repeat(512 * 1024);
        let mut weak = Vec::new();
        for n in 0..16 {
            let path = dir.path().join(format!("{n}.jsonl"));
            std::fs::write(&path, "").unwrap();
            append(&path, json!({"seq":1,"type":"user_message","text":text}));
            weak.push(Arc::downgrade(&cache.journal(&path).unwrap()));
        }
        let retained_text_bytes: usize = cache.entries.lock().unwrap().values().map(|entry| {
            let journal = entry.journal.lock().unwrap();
            let p = &journal.as_ref().unwrap().projection;
            p.rows.values().chain(p.tail.iter()).map(|v|v["text"].as_str().map_or(0, str::len)).sum::<usize>()
        }).sum();
        assert_eq!(retained_text_bytes, 16 * 2 * text.len());
        assert_eq!(cache.reap_idle_at(std::time::Instant::now() + CACHE_IDLE_TTL).unwrap(), 16);
        assert!(cache.entries.lock().unwrap().is_empty());
        assert!(weak.iter().all(|journal| journal.upgrade().is_none()));
        println!("idle cache: 16 histories, {retained_text_bytes} retained text bytes -> 0 (excluding metadata)");
    }

    #[test]
    fn complete_quota_snapshot_clears_previous_provider() {
        let (_dir, path, cache) = setup();
        append(
            &path,
            json!({"type":"rate_limit","seq":1,"plan":"OpenCode Go","windows":[{"id":"go/rolling","utilization":0.5}]}),
        );
        append(
            &path,
            json!({"type":"rate_limit","seq":2,"replace":true,"supported":false,"plan":"","windows":[]}),
        );
        let value = cache.read(&path, None, None, None).unwrap();
        let state = value["state"]
            .as_array()
            .unwrap()
            .iter()
            .find(|v| v["type"] == "rate_limit")
            .unwrap();
        assert_eq!(state["windows"], json!([]));
        assert_eq!(state["supported"], false);
    }

    #[test]
    fn snapshot_collapses_tokens_and_restores_current_state_outside_the_page() {
        let (_dir, path, cache) = setup();
        append(
            &path,
            json!({"seq":1,"type":"session_started","agent":"claude"}),
        );
        append(
            &path,
            json!({"seq":2,"type":"model_selected","model":"sonnet","effort":"high"}),
        );
        for n in 3..=50 {
            append(
                &path,
                json!({"seq":n,"type":"user_message","text":n.to_string()}),
            );
        }
        for n in 51..=150 {
            append(
                &path,
                json!({"seq":n,"type":"assistant_delta","item":"a","text":"好"}),
            );
        }
        append(
            &path,
            json!({"seq":151,"type":"approval_required","approval_id":"p","name":"shell"}),
        );
        let value = cache.read(&path, None, None, None).unwrap();
        assert_eq!(value["sequence"], 151);
        let events = value["events"].as_array().unwrap();
        assert_eq!(
            events
                .iter()
                .filter(|v| kind(v) == "assistant_message")
                .count(),
            1
        );
        assert_eq!(
            events
                .iter()
                .find(|v| kind(v) == "assistant_message")
                .unwrap()["text"],
            "好".repeat(100)
        );
        assert_eq!(
            events.iter().filter(|v| kind(v) == "user_message").count(),
            10
        );
        assert!(value["before"].as_u64().is_some());
        assert!(
            value["state"]
                .as_array()
                .unwrap()
                .iter()
                .any(|v| v["model"] == "sonnet")
        );
        assert!(
            value["state"]
                .as_array()
                .unwrap()
                .iter()
                .any(|v| v["approval_id"] == "p")
        );
        let epoch = value["epoch"].as_str().unwrap();
        let page = cache
            .read(&path, None, Some(epoch), value["before"].as_u64())
            .unwrap();
        assert_eq!(page["type"], "panel_history");
        assert!(
            page["events"]
                .as_array()
                .unwrap()
                .iter()
                .all(|v| seq(v) < value["before"].as_u64().unwrap())
        );
    }

    #[test]
    fn history_pages_load_ten_recent_then_twenty_older_complete_turns() {
        let mut projection = Projection::default();
        for turn in 0..55 {
            projection
                .apply(json!({"seq":turn * 2 + 1,"type":"user_message","text":turn.to_string()}))
                .unwrap();
            projection.apply(json!({"seq":turn * 2 + 2,"type":"assistant_message","item":format!("a-{turn}"),"text":"answer"})).unwrap();
        }
        let mut before = None;
        let mut seen = std::collections::BTreeSet::new();
        for expected in [10, 20, 20, 5] {
            let page = projection.page("turns", before);
            let events = page["events"].as_array().unwrap();
            assert_eq!(
                events.iter().filter(|v| kind(v) == "user_message").count(),
                expected
            );
            assert_eq!(kind(events.first().unwrap()), "user_message");
            for event in events {
                assert!(before.is_none_or(|cursor| seq(event) < cursor));
                assert!(seen.insert(seq(event)), "overlapping history pages");
            }
            before = page["before"].as_u64();
        }
        assert_eq!(before, None);
        assert_eq!(seen, (1..=110).collect());
    }

    #[test]
    fn origin_page_starts_at_the_first_event_and_stops_after_the_first_user_turn() {
        let mut projection = Projection::default();
        projection.apply(json!({"seq":1,"type":"session_started","agent":"codex"})).unwrap();
        for turn in 0..30 {
            projection
                .apply(json!({"seq":turn * 2 + 2,"type":"user_message","text":format!("第 {turn} 句")}))
                .unwrap();
            projection.apply(json!({"seq":turn * 2 + 3,"type":"assistant_message","item":format!("a-{turn}"),"text":"answer"})).unwrap();
        }
        let origin = projection.origin("e");
        assert_eq!(origin["type"], "panel_origin");
        assert_eq!(origin["before"], Value::Null);
        assert_eq!(origin["origin_complete"], true);
        assert_eq!(origin["events"].as_array().unwrap().iter().map(seq).collect::<Vec<_>>(), vec![2, 3]);
        assert_eq!(origin["events"][0]["text"], "第 0 句");
        assert_eq!(origin["upper"], 4);
        assert!(origin["state"].as_array().unwrap().iter().any(|v| kind(v) == "session_started"));
    }

    #[test]
    fn origin_page_without_any_user_turn_is_complete() {
        let mut projection = Projection::default();
        projection.apply(json!({"seq":1,"type":"session_started","agent":"codex"})).unwrap();
        projection.apply(json!({"seq":2,"type":"notice","message":"hi"})).unwrap();
        let origin = projection.origin("e");
        assert_eq!(origin["origin_complete"], true);
        assert_eq!(origin["events"].as_array().unwrap().iter().map(seq).collect::<Vec<_>>(), vec![2]);
    }

    #[test]
    fn origin_page_is_incomplete_when_the_budget_stops_before_the_first_user_turn() {
        let mut projection = Projection::default();
        for n in 1..=(PAGE_ROWS as u64 + 10) {
            projection.apply(json!({"seq":n,"type":"notice","message":"legacy"})).unwrap();
        }
        projection.apply(json!({"seq":1000,"type":"user_message","text":"真正的第一句"})).unwrap();
        let origin = projection.origin("e");
        assert_eq!(origin["origin_complete"], false);
        assert!(origin["events"].as_array().unwrap().iter().all(|v| kind(v) != "user_message"));
    }

    #[test]
    fn history_cache_origin_reads_the_journal_from_its_start() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.jsonl");
        append(&path, json!({"seq":1,"type":"session_started","agent":"codex"}));
        for turn in 0..30 {
            append(&path, json!({"seq":turn * 2 + 2,"type":"user_message","text":format!("第 {turn} 句")}));
            append(&path, json!({"seq":turn * 2 + 3,"type":"assistant_message","item":format!("a-{turn}"),"text":"答"}));
        }
        let cache = HistoryCache::default();
        let latest = cache.read(&path, None, None, None).unwrap();
        assert!(latest["before"].as_u64().is_some());
        let entry = cache.journal(&path).unwrap();
        let origin = HistoryCache::snapshot(&entry, None, None, None, true).unwrap();
        assert_eq!(origin["type"], "panel_origin");
        assert_eq!(origin["epoch"], latest["epoch"]);
        assert_eq!(origin["sequence"], latest["sequence"]);
        assert_eq!(origin["origin_complete"], true);
        assert_eq!(origin["events"].as_array().unwrap().iter().map(seq).collect::<Vec<_>>(), vec![2, 3]);
        assert_eq!(origin["events"][0]["text"], "第 0 句");
    }

    #[test]
    fn tool_heavy_turns_are_not_split_by_row_or_byte_budgets() {
        let mut projection = Projection::default();
        let mut sequence = 0;
        for turn in 0..31 {
            sequence += 1;
            projection
                .apply(json!({"seq":sequence,"type":"user_message","text":turn.to_string()}))
                .unwrap();
            if turn == 11 || turn == 30 {
                for tool in 0..220 {
                    sequence += 1;
                    projection.apply(json!({"seq":sequence,"type":"tool_completed","call_id":format!("{turn}-{tool}"),"success":true,"output":"x".repeat(10_000)})).unwrap();
                }
            }
            sequence += 1;
            projection.apply(json!({"seq":sequence,"type":"assistant_message","item":format!("a-{turn}"),"text":"answer"})).unwrap();
        }
        let initial = projection.page("heavy", None);
        let older = projection.page("heavy", initial["before"].as_u64());
        for (page, expected) in [(&initial, 10), (&older, 20)] {
            let events = page["events"].as_array().unwrap();
            assert_eq!(
                events.iter().filter(|v| kind(v) == "user_message").count(),
                expected
            );
            assert_eq!(
                events
                    .iter()
                    .filter(|v| kind(v) == "tool_completed")
                    .count(),
                220
            );
            assert_eq!(kind(events.first().unwrap()), "user_message");
            assert!(page.to_string().len() > PAGE_BYTES);
        }
    }

    #[test]
    fn monitoring_cache_matches_journal_states_without_retaining_transcripts() {
        let mut full=Projection::default();let mut small=Projection::default();
        let mut sequence=0;
        let mut check=|mut event:Value| {
            sequence+=1;event["seq"]=json!(sequence);
            full.apply(event.clone()).unwrap();small.apply(event).unwrap();small.prune_observation();
            let a=full.task(None);let b=small.task(None);
            for field in ["status","sequence","accepted","finished","needs_follow_up","pending","workers","request_id"] {assert_eq!(a[field],b[field],"{field} at {sequence}");}
            assert!(small.rows.len()<=11);assert!(small.tail.is_empty());assert!(small.tool_requests.is_empty());
        };
        check(json!({"type":"session_started","capabilities":["session_wake_v1"]}));
        for turn in 0..24 {
            check(json!({"type":"user_message","request_id":format!("task-{turn}"),"text":"private goal"}));
            check(json!({"type":"turn_started"}));
            for tool in 0..50 {
                check(json!({"type":"tool_requested","call_id":format!("tool-{tool}"),"arguments":{"large":"private transcript"}}));
                check(json!({"type":"approval_required","call_id":format!("tool-{tool}"),"approval_id":"approval"}));
                check(json!({"type":"approval_resolved","call_id":format!("tool-{tool}"),"approval_id":"approval","decision":"allow_once"}));
                check(json!({"type":"tool_started","call_id":format!("tool-{tool}")}));
                check(json!({"type":"tool_completed","call_id":format!("tool-{tool}"),"output":"private result"}));
            }
            check(json!({"type":"assistant_message","text":"private answer"}));
            check(json!({"type":"turn_completed","needs_follow_up":turn%2==0}));
            check(json!({"type":"tasks_updated","tasks":[{"id":"worker","state":"running"}]}));
            check(json!({"type":"tasks_updated","tasks":[]}));
        }
        assert!(!serde_json::to_string(&small.rows).unwrap().contains("private"));
    }

    #[test]
    fn histories_without_user_turns_keep_resource_budgets_and_make_progress() {
        let mut projection = Projection::default();
        for n in 1..=250 {
            projection
                .apply(json!({"seq":n,"type":"notice","message":"legacy history"}))
                .unwrap();
        }
        let initial = projection.page("legacy", None);
        assert_eq!(initial["events"].as_array().unwrap().len(), PAGE_ROWS);
        let older = projection.page("legacy", initial["before"].as_u64());
        assert_eq!(older["events"].as_array().unwrap().len(), 50);
        assert_eq!(older["before"], Value::Null);
        let mut oversized = Projection::default();
        oversized
            .apply(json!({"seq":1,"type":"notice","message":"x".repeat(PAGE_BYTES + 1)}))
            .unwrap();
        let page = oversized.page("oversized", None);
        assert_eq!(page["events"].as_array().unwrap().len(), 1);
        assert_eq!(page["before"], Value::Null);
    }

    #[test]
    fn resume_reads_only_the_unseen_tail_and_falls_back_for_invalid_or_old_cursors() {
        let (_dir, path, cache) = setup();
        append(&path, json!({"seq":1,"type":"user_message","text":"first"}));
        let snapshot = cache.read(&path, None, None, None).unwrap();
        let epoch = snapshot["epoch"].as_str().unwrap();
        append(
            &path,
            json!({"seq":2,"type":"assistant_delta","item":"a","text":"new"}),
        );
        let delta = cache.read(&path, Some(1), Some(epoch), None).unwrap();
        assert_eq!(delta["type"], "panel_delta");
        assert_eq!(delta["events"].as_array().unwrap().len(), 1);
        assert_eq!(delta["events"][0]["seq"], 2);
        assert_eq!(
            cache.read(&path, Some(2), Some(epoch), None).unwrap()["events"],
            json!([])
        );
        assert_eq!(
            cache.read(&path, Some(3), Some(epoch), None).unwrap()["type"],
            "panel_snapshot"
        );
        assert_eq!(
            cache.read(&path, Some(2), Some("stale"), None).unwrap()["type"],
            "panel_snapshot"
        );
        for n in 3..=1100 {
            append(
                &path,
                json!({"seq":n,"type":"assistant_delta","item":"a","text":"x"}),
            );
        }
        assert_eq!(
            cache.read(&path, Some(1), Some(epoch), None).unwrap()["type"],
            "panel_snapshot"
        );
    }

    #[test]
    fn broker_restart_keeps_epoch_but_replaced_journal_does_not() {
        let (_dir, path, cache) = setup();
        append(&path, json!({"seq":1,"type":"user_message","text":"first"}));
        let initial = cache.read(&path, None, None, None).unwrap();
        append(&path, json!({"seq":2,"type":"assistant_message","text":"answer"}));
        cache.read(&path, None, None, None).unwrap();
        let restarted = HistoryCache::default();
        let resumed = restarted.read(&path, Some(1), initial["epoch"].as_str(), None).unwrap();
        assert_eq!(initial["epoch"], resumed["epoch"]);
        assert_eq!(resumed["type"], "panel_delta");
        std::fs::write(&path, "{\"seq\":1,\"type\":\"user_message\",\"text\":\"new\"}\n").unwrap();
        let replaced = HistoryCache::default().read(&path, Some(2), initial["epoch"].as_str(), None).unwrap();
        assert_ne!(initial["epoch"], replaced["epoch"]);
    }

    #[test]
    fn incomplete_append_never_advances_the_cursor_and_log_replacement_resets_epoch() {
        let (_dir, path, cache) = setup();
        append(&path, json!({"seq":1,"type":"user_message","text":"old"}));
        let old = cache.read(&path, None, None, None).unwrap();
        std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(b"{\"seq\":2,")
            .unwrap();
        assert_eq!(
            cache
                .read(&path, Some(1), old["epoch"].as_str(), None)
                .unwrap()["sequence"],
            1
        );
        std::fs::OpenOptions::new()
            .append(true)
            .open(&path)
            .unwrap()
            .write_all(b"\"type\":\"turn_completed\"}\n")
            .unwrap();
        assert_eq!(
            cache
                .read(&path, Some(1), old["epoch"].as_str(), None)
                .unwrap()["sequence"],
            2
        );
        std::fs::write(&path, "").unwrap();
        let reset = cache
            .read(&path, Some(2), old["epoch"].as_str(), None)
            .unwrap();
        assert_ne!(old["epoch"], reset["epoch"]);
        assert_eq!(reset["sequence"], 0);
        assert!(
            cache
                .read(&path, None, old["epoch"].as_str(), Some(1))
                .is_err()
        );
    }

    #[tokio::test]
    async fn large_unicode_snapshot_chunks_reassemble_without_exceeding_frame_limits() {
        let (mut tx, mut rx) = tokio::io::duplex(1024);
        let value = json!({"type":"panel_snapshot","text":"中文🦀".repeat(100_000)});
        let expected = value.clone();
        let send_task = tokio::spawn(async move {
            send(&mut tx, &value).await.unwrap();
        });
        let mut bytes = Vec::new();
        rx.read_to_end(&mut bytes).await.unwrap();
        send_task.await.unwrap();
        let mut staged = String::new();
        let mut begins = 0;
        let mut ends = 0;
        while let Some((HostFrame::Output(frame), used)) = HostFrame::decode(&bytes).unwrap() {
            bytes.drain(..used);
            assert!(frame.len() < 256 * 1024);
            let event: Value = serde_json::from_slice(&frame).unwrap();
            match kind(&event) {
                "panel_sync_begin" => begins += 1,
                "panel_sync_part" => staged.push_str(event["data"].as_str().unwrap()),
                "panel_sync_end" => ends += 1,
                _ => panic!("unexpected envelope"),
            }
        }
        assert_eq!((begins, ends), (1, 1));
        assert_eq!(serde_json::from_str::<Value>(&staged).unwrap(), expected);
    }

    #[tokio::test]
    async fn attached_old_host_only_wakes_the_journal_reader_and_never_receives_replay() {
        let (_dir, path, _) = setup();
        append(&path, json!({"seq":1,"type":"user_message","text":"old"}));
        let (client, proxy) = UnixStream::pair().unwrap();
        let (rd, wr) = proxy.into_split();
        let (upstream, mut host) = UnixStream::pair().unwrap();
        let server_path = path.clone();
        let task = tokio::spawn(serve(
            Arc::new(HistoryCache::default()),
            server_path,
            rd,
            wr,
            upstream,
            vec![],
            None,
            None,
            None,
        ));
        let (mut read_client, mut write_client) = client.into_split();
        async fn next(rd: &mut tokio::net::unix::OwnedReadHalf) -> Value {
            let mut header = [0u8; 5];
            rd.read_exact(&mut header).await.unwrap();
            let length = u32::from_be_bytes(header[1..].try_into().unwrap()) as usize;
            let mut bytes = vec![0; length];
            rd.read_exact(&mut bytes).await.unwrap();
            serde_json::from_slice(&bytes).unwrap()
        }
        let initial = next(&mut read_client).await;
        assert_eq!(initial["type"], "panel_snapshot");
        append(
            &path,
            json!({"seq":2,"type":"assistant_delta","item":"a","text":"one"}),
        );
        append(
            &path,
            json!({"seq":3,"type":"assistant_delta","item":"a","text":"two"}),
        );
        // Even if a host buffer omitted seq 2, disk catch-up cannot lose it.
        host.write_all(
            &HostFrame::Output(b"{\"seq\":3,\"type\":\"assistant_delta\"}\n".to_vec()).to_bytes(),
        )
        .await
        .unwrap();
        let delta = next(&mut read_client).await;
        assert_eq!(delta["events"].as_array().unwrap().len(), 2);
        let prompt = texo_proto::attach::ClientFrame::Input(
            b"{\"type\":\"prompt\",\"text\":\"go\"}\n".to_vec(),
        )
        .to_bytes();
        write_client.write_all(&prompt).await.unwrap();
        let mut seen = vec![0; prompt.len()];
        host.read_exact(&mut seen).await.unwrap();
        assert_eq!(
            seen, prompt,
            "the broker must never send replay or alter user input"
        );
        drop(write_client);
        drop(read_client);
        task.await.unwrap().unwrap();
    }

    #[test]
    fn provisional_configuration_applied_never_overwrites_unresolved_configuration_error_in_state() {
        let (_dir, path, cache) = setup();
        append(&path, json!({"seq":1,"type":"session_started","agent":"antigravity"}));
        append(&path, json!({
            "seq":2,
            "type":"configuration_error",
            "reason":"auth_required",
            "message":"Antigravity is not signed in; run `agy acp --login` on the execution machine, then reconnect this session."
        }));
        append(&path, json!({
            "seq":3,
            "type":"configuration_applied",
            "source":"antigravity",
            "provisional":true
        }));
        append(&path, json!({
            "seq":4,
            "type":"configuration_applied",
            "source":"antigravity",
            "thread_id":null
        }));
        let snap1 = cache.read(&path, None, None, None).unwrap();
        let state_cfg1 = snap1["state"]
            .as_array()
            .unwrap()
            .iter()
            .find(|e| matches!(e["type"].as_str(), Some("configuration_error" | "configuration_applied")))
            .unwrap();
        assert_eq!(state_cfg1["type"], "configuration_error");

        append(&path, json!({
            "seq":5,
            "type":"configuration_applied",
            "source":"antigravity",
            "model":"gemini-test",
            "thread_id":"agy-1"
        }));
        let snap2 = cache.read(&path, None, None, None).unwrap();
        let state_cfg2 = snap2["state"]
            .as_array()
            .unwrap()
            .iter()
            .find(|e| matches!(e["type"].as_str(), Some("configuration_error" | "configuration_applied")))
            .unwrap();
        assert_eq!(state_cfg2["type"], "configuration_applied");
        assert_eq!(state_cfg2["model"], "gemini-test");
    }

    fn write_large_delta_journal(path: &Path, turns: usize, deltas_per_turn: usize) -> u64 {
        use std::io::Write;
        let mut out = std::io::BufWriter::new(std::fs::File::create(path).unwrap());
        let mut n: u64 = 0;
        let mut emit = |v: Value| {
            n += 1;
            let mut obj = v;
            obj["seq"] = json!(n);
            writeln!(out, "{obj}").unwrap();
        };
        emit(json!({"type":"session_started","agent":"codex","capabilities":["model_control"]}));
        emit(json!({"type":"model_selected","model":"gpt-5.4","effort":"high"}));
        for turn in 0..turns {
            emit(json!({"type":"user_message","request_id":format!("req-{turn}"),"text":format!("turn prompt {turn}")}));
            emit(json!({"type":"turn_started"}));
            let call_id = format!("call-{turn}");
            emit(json!({"type":"tool_requested","call_id":call_id,"name":"shell","summary":format!("echo {turn}")}));
            emit(json!({"type":"tool_started","call_id":call_id}));
            emit(json!({"type":"tool_completed","call_id":call_id,"success":true,"output":"ok\n"}));
            let item = format!("msg-{turn}");
            for d in 0..deltas_per_turn {
                emit(json!({"type":"assistant_delta","item":item,"text":format!("chunk-{d} ")}));
            }
            emit(json!({"type":"assistant_message","item":item,"text":format!("final answer {turn}")}));
            emit(json!({"type":"turn_completed"}));
        }
        out.flush().unwrap();
        n
    }

    #[test]
    fn checkpoint_round_trip_matches_full_replay_and_handles_trailing_appends() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.jsonl");
        let ref_path = dir.path().join("ref-events.jsonl");
        let last = write_large_delta_journal(&path, 25, 160);
        assert!(std::fs::metadata(&path).unwrap().len() > CHECKPOINT_MIN_BYTES);
        std::fs::copy(&path, &ref_path).unwrap();

        let cache = HistoryCache::default();
        let cold_snap = cache.read(&path, None, None, None).unwrap();
        assert!(checkpoint_path(&path).exists(), "cold load over threshold should persist checkpoint");

        // Evict from memory and reload via checkpoint.
        assert_eq!(cache.reap_idle_at(std::time::Instant::now() + CACHE_IDLE_TTL).unwrap(), 1);
        let from_ckpt = cache.read(&path, None, None, None).unwrap();
        assert_eq!(from_ckpt, cold_snap);
        let epoch = cold_snap["epoch"].as_str().unwrap().to_owned();

        // Compare against a clean reference cache without any checkpoint.
        let reference = HistoryCache::default();
        let ref_snap = reference.read(&ref_path, None, None, None).unwrap();
        assert_eq!(from_ckpt["events"], ref_snap["events"]);
        assert_eq!(from_ckpt["state"], ref_snap["state"]);
        assert_eq!(from_ckpt["before"], ref_snap["before"]);
        assert_eq!(from_ckpt["sequence"], ref_snap["sequence"]);

        // Delta resume and pagination after checkpoint reload must work identically.
        let delta = cache.read(&path, Some(last - 5), Some(&epoch), None).unwrap();
        assert_eq!(delta["type"], "panel_delta");
        assert_eq!(delta["events"].as_array().unwrap().len(), 5);
        let before = from_ckpt["before"].as_u64().unwrap();
        let older = cache.read(&path, None, Some(&epoch), Some(before)).unwrap();
        let ref_older = reference.read(&ref_path, None, Some(ref_snap["epoch"].as_str().unwrap()), Some(before)).unwrap();
        assert_eq!(older["events"], ref_older["events"]);

        // Append trailing events after eviction; reload should read only the tail.
        assert_eq!(cache.reap_idle_at(std::time::Instant::now() + CACHE_IDLE_TTL).unwrap(), 1);
        for extra in [
            json!({"seq": last + 1, "type": "user_message", "request_id": "req-tail", "text": "follow-up"}),
            json!({"seq": last + 2, "type": "turn_started"}),
            json!({"seq": last + 3, "type": "assistant_delta", "item": "tail-msg", "text": "hello "}),
            json!({"seq": last + 4, "type": "assistant_delta", "item": "tail-msg", "text": "world"}),
            json!({"seq": last + 5, "type": "assistant_message", "item": "tail-msg", "text": "hello world"}),
            json!({"seq": last + 6, "type": "turn_completed"}),
        ] {
            append(&path, extra.clone());
            append(&ref_path, extra);
        }
        let after_append = cache.read(&path, Some(last), Some(&epoch), None).unwrap();
        assert_eq!(after_append["type"], "panel_delta");
        assert_eq!(after_append["sequence"], last + 6);
        assert_eq!(after_append["events"].as_array().unwrap().len(), 6);
        let full_after = cache.read(&path, None, None, None).unwrap();
        let ref_after = reference.read(&ref_path, None, None, None).unwrap();
        assert_eq!(full_after["events"], ref_after["events"]);
        assert_eq!(full_after["state"], ref_after["state"]);
    }

    #[test]
    fn checkpoint_invalidates_on_corruption_truncation_rewrite_and_fork() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.jsonl");
        let last = write_large_delta_journal(&path, 25, 160);
        let cache = HistoryCache::default();
        let baseline = cache.read(&path, None, None, None).unwrap();
        assert!(checkpoint_path(&path).exists());

        // 1. Corrupt sidecar falls back cleanly.
        assert_eq!(cache.reap_idle_at(std::time::Instant::now() + CACHE_IDLE_TTL).unwrap(), 1);
        std::fs::write(checkpoint_path(&path), b"{corrupt json").unwrap();
        let recovered = cache.read(&path, None, None, None).unwrap();
        assert_eq!(recovered["events"], baseline["events"]);
        assert_eq!(recovered["sequence"], last);

        // 2. In-place rewrite keeping first line and >= length invalidates via tail_hash.
        assert_eq!(cache.reap_idle_at(std::time::Instant::now() + CACHE_IDLE_TTL).unwrap(), 1);
        let mut raw = std::fs::read_to_string(&path).unwrap();
        let needle = "\"final answer 24\"";
        assert!(raw.contains(needle));
        raw = raw.replace(needle, "\"rewritten-end 24\"");
        std::fs::write(&path, raw).unwrap();
        let rewritten = cache.read(&path, None, None, None).unwrap();
        assert!(rewritten["events"].as_array().unwrap().iter().any(|e| e["text"] == "rewritten-end 24"));

        // 3. Truncation invalidates checkpoint and starts a new epoch.
        assert_eq!(cache.reap_idle_at(std::time::Instant::now() + CACHE_IDLE_TTL).unwrap(), 1);
        std::fs::write(&path, "{\"seq\":1,\"type\":\"user_message\",\"text\":\"truncated\"}\n").unwrap();
        let truncated = cache.read(&path, None, None, None).unwrap();
        assert_ne!(truncated["epoch"], baseline["epoch"]);
        assert_eq!(truncated["sequence"], 1);
        assert_eq!(truncated["events"].as_array().unwrap()[0]["text"], "truncated");

        // 4. fork.json bypasses checkpoint.
        let fork_dir = dir.path().join("forked");
        std::fs::create_dir(&fork_dir).unwrap();
        let fork_path = fork_dir.join("events.jsonl");
        let _ = write_large_delta_journal(&fork_path, 25, 160);
        let fork_cache = HistoryCache::default();
        let _ = fork_cache.read(&fork_path, None, None, None).unwrap();
        assert!(checkpoint_path(&fork_path).exists());
        assert_eq!(fork_cache.reap_idle_at(std::time::Instant::now() + CACHE_IDLE_TTL).unwrap(), 1);
        std::fs::write(fork_dir.join("fork.json"), r#"{"source":"parent"}"#).unwrap();
        let forked = fork_cache.read(&fork_path, None, None, None).unwrap();
        assert!(forked["epoch"].as_str().unwrap().ends_with("-fork-selection-v1"));
    }

    #[test]
    fn antigravity_bulk_replay_hides_and_restores_identically_over_64kib() {
        use std::io::Write;
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.jsonl");
        let mut events = replay_fixture("antigravity");
        // Pad with a large tool output so remaining > 64 KiB triggers buffered tail + FastDelta.
        let mut padded = Vec::new();
        let mut next_seq: u64 = 0;
        let mut push = |mut v: Value| {
            next_seq += 1;
            v["seq"] = json!(next_seq);
            padded.push(v);
        };
        push(events.remove(0)); // session_started
        push(json!({"type":"tool_requested","call_id":"pad","name":"read","summary":"big"}));
        push(json!({"type":"tool_completed","call_id":"pad","success":true,"output":"x".repeat(70 * 1024)}));
        for e in events {
            push(e);
        }
        push(json!({"type":"reasoning_message","item":"replay-thought","text":"New corrected observation"}));
        let mut f = std::fs::File::create(&path).unwrap();
        for e in &padded {
            writeln!(f, "{e}").unwrap();
        }
        drop(f);
        let mut expected = Projection::default();
        for e in padded {
            expected.apply(e).unwrap();
        }
        let cache = HistoryCache::default();
        let entry = cache.journal(&path).unwrap();
        let stored = entry.lock().unwrap();
        let actual = &stored.as_ref().unwrap().projection;
        assert_eq!(actual.rows, expected.rows);
        assert_eq!(actual.tail, expected.tail);
        assert_eq!(actual.rewritten_at, expected.rewritten_at);
        assert_eq!(actual.replay_items, expected.replay_items);
    }

    #[test]
    #[ignore = "manual cold-open latency benchmark"]
    fn cold_open_journal_benchmark() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("events.jsonl");
        let last = write_large_delta_journal(&path, 80, 1200);
        let bytes = std::fs::metadata(&path).unwrap().len();
        let cache = HistoryCache::default();
        let t0 = std::time::Instant::now();
        let snap = cache.read(&path, None, None, None).unwrap();
        let first_cold = t0.elapsed();
        let epoch = snap["epoch"].as_str().unwrap().to_owned();
        let ckpt_bytes = std::fs::metadata(checkpoint_path(&path)).unwrap().len();

        cache.reap_idle_at(std::time::Instant::now() + CACHE_IDLE_TTL).unwrap();
        let t1 = std::time::Instant::now();
        let snap2 = cache.read(&path, None, None, None).unwrap();
        let checkpoint_cold = t1.elapsed();
        assert_eq!(snap2["sequence"], last);

        let t2 = std::time::Instant::now();
        let delta = cache.read(&path, Some(last), Some(&epoch), None).unwrap();
        let warm_delta = t2.elapsed();
        assert_eq!(delta["type"], "panel_delta");
        println!(
            "journal={} KiB checkpoint={} KiB first_cold={:?} checkpoint_cold={:?} warm_delta={:?}",
            bytes / 1024,
            ckpt_bytes / 1024,
            first_cold,
            checkpoint_cold,
            warm_delta
        );
    }
}
