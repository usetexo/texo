//! Engine-owned background E2EE sync orchestration (M3).
//!
//! Moves periodic cloud replica sync and state broadcasts into `texo-broker` (`texo engine`),
//! sharing `texo-crypto`, `texo-layout::sync_codec`, and `texo-layout::sync_scheduler`.
//! Reads `sync-account.json`, `web-vault.key`, and `settings.json` (`syncServer`);
//! stays cleanly in `phase = "off"` with zero network traffic when not logged in.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use serde_json::{Value, json};
use texo_proto::broker::{EngineSyncState, Event};
use tokio::sync::{Notify, broadcast};
use tokio::time::Instant;

#[derive(Clone)]
pub(crate) struct AccountCredentials {
    email: String,
    pub(crate) server: String,
    pub(crate) token: String,
    pub(crate) master_key: Vec<u8>,
}

#[derive(Default)]
struct BackgroundRetry {
    failures: u32,
    until: Option<Instant>,
}

impl BackgroundRetry {
    fn failed(&mut self, now: Instant) {
        let delay = texo_layout::sync_scheduler::REPLICA_TICK_MS
            .saturating_mul(1 << self.failures.min(4))
            .min(300_000);
        self.failures = self.failures.saturating_add(1);
        self.until = Some(now + Duration::from_millis(delay));
    }

    fn blocked(&self, now: Instant) -> bool {
        self.until.is_some_and(|until| now < until)
    }
}

// In-memory proof that this Engine reached a page boundary with no more records.
// A cold start or different account must take the normal rebase path.
#[derive(PartialEq, Eq)]
struct PullScope {
    server: String,
    email: String,
    partition: String,
    key_digest: [u8; 32],
}

impl PullScope {
    fn new(root: &Path, creds: &AccountCredentials) -> Self {
        use sha2::{Digest, Sha256};
        Self {
            server: creds.server.clone(),
            email: creds.email.clone(),
            partition: texo_layout::host::account_fingerprint(root),
            key_digest: Sha256::digest(&creds.master_key).into(),
        }
    }
}

pub struct SyncEngine {
    root: PathBuf,
    events: broadcast::Sender<Event>,
    state: Mutex<EngineSyncState>,
    sync_lock: tokio::sync::Mutex<()>,
    wake: Notify,
    retry: Mutex<BackgroundRetry>,
    completed_pull: Mutex<Option<(PullScope, (u64, i64))>>,
}

impl SyncEngine {
    pub fn new(root: PathBuf, events: broadcast::Sender<Event>) -> Arc<Self> {
        let initial = initial_state(&root);
        Arc::new(Self {
            root,
            events,
            state: Mutex::new(initial),
            sync_lock: tokio::sync::Mutex::new(()),
            wake: Notify::new(),
            retry: Mutex::default(),
            completed_pull: Mutex::default(),
        })
    }

    #[cfg(any(texo_internal, test))]
    pub(crate) fn local_control_plane_changed(&self) {
        self.broadcast_control_plane_changed();
        self.wake.notify_one();
    }
    fn broadcast_control_plane_changed(&self) {
        let seq = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.revision += 1;
            st.revision as i64
        };
        let _ = self.events.send(Event::ControlPlaneChanged { scope: "control_plane".into(), seq });
    }
    pub fn status(&self) -> EngineSyncState {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Reload credentials/config from disk (called after UI completes login/register/logout/edit).
    pub fn reload_account(&self) -> EngineSyncState {
        *self.retry.lock().unwrap_or_else(|e| e.into_inner()) = BackgroundRetry::default();
        *self
            .completed_pull
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = None;
        let creds = load_credentials(&self.root);
        let next = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            match creds {
                Some(c) => {
                    let changed = st.account.as_deref() != Some(c.email.as_str());
                    st.account = Some(c.email);
                    if st.phase == "off" || changed {
                        st.phase = "idle".into();
                        st.error = None;
                    }
                }
                None => {
                    st.phase = "off".into();
                    st.account = None;
                    st.error = None;
                    st.has_recovery = None;
                }
            }
            st.revision += 1;
            st.clone()
        };
        let _ = self.events.send(Event::SyncStateChanged {
            status: next.clone(),
        });
        if next.account.is_some() {
            self.wake.notify_one();
        }
        next
    }

    /// Trigger an immediate sync round and return the resulting status snapshot.
    pub async fn sync_now(&self, _reason: Option<&str>) -> EngineSyncState {
        self.sync_round(false).await
    }

    async fn sync_round(&self, background: bool) -> EngineSyncState {
        let _guard = self.sync_lock.lock().await;
        if background
            && self
                .retry
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .blocked(Instant::now())
        {
            return self.status();
        }
        let Some(creds) = load_credentials(&self.root) else {
            if background {
                return self.status();
            }
            return self.reload_account();
        };
        let http = match reqwest::Client::builder()
            .timeout(Duration::from_secs(30))
            .redirect(reqwest::redirect::Policy::none())
            .build()
        {
            Ok(c) => c,
            Err(e) => {
                return self.set_failed(Some(creds.email), format!("Failed to initialize sync client: {e}"));
            }
        };
        let transport = HttpReplicaTransport {
            http,
            server: creds.server.clone(),
            token: creds.token.clone(),
            next_page: Mutex::default(),
        };
        self.sync_with_transport(&creds, &transport).await
    }

    /// Spawn the 30-second periodic background sync loop (governed by `texo_layout::sync_scheduler`).
    pub fn spawn_background(self: &Arc<Self>) {
        let engine = Arc::clone(self);
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_millis(
                texo_layout::sync_scheduler::REPLICA_TICK_MS,
            ));
            tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            // Skip immediate boot tick so startup stays non-blocking; UI or reload wakes when ready.
            tick.tick().await;
            loop {
                tokio::select! {
                    _ = tick.tick() => {}
                    _ = engine.wake.notified() => {}
                }
                let _ = engine.sync_round(true).await;
            }
        });
    }

    async fn sync_with_transport<T: ReplicaTransport>(
        &self,
        creds: &AccountCredentials,
        transport: &T,
    ) -> EngineSyncState {
        {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.phase = "syncing".into();
            st.account = Some(creds.email.clone());
            st.error = None;
            st.revision += 1;
            let _ = self
                .events
                .send(Event::SyncStateChanged { status: st.clone() });
        }

        let scope = PullScope::new(&self.root, creds);
        let completed = self
            .completed_pull
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
            .filter(|(previous, _)| *previous == scope)
            .map(|(_, point)| point);
        let mut outcome = SyncOutcome {
            completed,
            ..SyncOutcome::default()
        };
        let result = run_replica_sync(&self.root, &creds.master_key, transport, &mut outcome).await;
        *self
            .completed_pull
            .lock()
            .unwrap_or_else(|e| e.into_inner()) = outcome.completed.map(|point| (scope, point));
        // Pull has already committed; publish even if the following push failed.
        if outcome.pulled_control_plane { self.broadcast_control_plane_changed(); }
        match result {
            Ok(()) => {
                *self.retry.lock().unwrap_or_else(|e| e.into_inner()) = BackgroundRetry::default();
                let now_ms = SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map(|d| d.as_millis() as u64)
                    .unwrap_or(0);
                let next = {
                    let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
                    st.phase = "idle".into();
                    st.account = Some(creds.email.clone());
                    st.last_synced_ms = Some(now_ms);
                    st.error = None;
                    if let Some(has_rec) = outcome.has_recovery {
                        st.has_recovery = Some(has_rec);
                    }
                    st.revision += 1;
                    st.clone()
                };
                if outcome.pulled_layout {
                    let _ = self.events.send(Event::LayoutChanged {
                        revision: next.revision,
                    });
                }
                if outcome.pulled_any {
                    let _ = self.events.send(Event::VaultChanged {
                        revision: next.revision,
                    });
                }
                let _ = self.events.send(Event::SyncStateChanged {
                    status: next.clone(),
                });
                next
            }
            Err(err) => self.set_failed(Some(creds.email.clone()), format!("{err:#}")),
        }
    }

    fn set_failed(&self, account: Option<String>, message: String) -> EngineSyncState {
        self.retry
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .failed(Instant::now());
        let next = {
            let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
            st.phase = "failed".into();
            st.account = account;
            st.error = Some(message);
            st.revision += 1;
            st.clone()
        };
        let _ = self.events.send(Event::SyncStateChanged {
            status: next.clone(),
        });
        next
    }
}

fn initial_state(root: &Path) -> EngineSyncState {
    match load_credentials(root) {
        Some(c) => EngineSyncState {
            phase: "idle".into(),
            account: Some(c.email),
            last_synced_ms: None,
            error: None,
            has_recovery: None,
            revision: 0,
        },
        None => EngineSyncState {
            phase: "off".into(),
            account: None,
            last_synced_ms: None,
            error: None,
            has_recovery: None,
            revision: 0,
        },
    }
}

pub(crate) fn load_credentials(root: &Path) -> Option<AccountCredentials> {
    let key_bytes = std::fs::read(root.join("web-vault.key")).ok()?;
    if key_bytes.len() != 32 {
        return None;
    }
    let account: Value =
        serde_json::from_slice(&std::fs::read(root.join("sync-account.json")).ok()?).ok()?;
    let token = account.get("token")?.as_str()?.trim().to_string();
    let email = account
        .get("email")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    if token.is_empty() || email.is_empty() {
        return None;
    }
    let settings = crate::settings_engine::read_settings_at(root).ok()?;
    let server = settings
        .get("syncServer")?
        .as_str()?
        .trim()
        .trim_end_matches('/')
        .to_string();
    if server.is_empty() {
        return None;
    }
    Some(AccountCredentials {
        email,
        server,
        token,
        master_key: key_bytes,
    })
}

#[derive(Default)]
struct SyncOutcome {
    completed: Option<(u64, i64)>,
    pulled_any: bool,
    pulled_layout: bool,
    pulled_control_plane: bool,
    has_recovery: Option<bool>,
}

trait ReplicaTransport: Send + Sync {
    async fn state(&self) -> Result<(u16, Value)>;
    async fn changes(&self, after: u64, upper: Option<u64>, epoch: i64) -> Result<(u16, Value)>;
    async fn push(&self, epoch: i64, mutations: &[Value]) -> Result<(u16, Value)>;
}

struct HttpReplicaTransport {
    http: reqwest::Client,
    server: String,
    token: String,
    next_page: Mutex<Option<Instant>>,
}

// Pace only multi-page downloads. Include transfer and local apply time in
// the budget so slow connections and single-page updates get no added delay.
fn page_budget(bytes: usize) -> Duration {
    Duration::from_secs_f64(bytes as f64 / (64.0 * 1024.0))
}

impl ReplicaTransport for HttpReplicaTransport {
    async fn state(&self) -> Result<(u16, Value)> {
        let resp = self
            .http
            .get(format!("{}/v2/replica/state", self.server))
            .bearer_auth(&self.token)
            .send()
            .await
            .context("Failed to query remote sync status")?;
        let status = resp.status().as_u16();
        let bytes = resp.bytes().await.context("Failed to read remote status")?;
        let body: Value = serde_json::from_slice(&bytes).context("Invalid remote status response")?;
        Ok((status, body))
    }

    async fn changes(&self, after: u64, upper: Option<u64>, epoch: i64) -> Result<(u16, Value)> {
        let resume = self
            .next_page
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take();
        if let Some(deadline) = resume {
            tokio::time::sleep_until(deadline).await;
        }
        let started = Instant::now();
        let mut url = format!("{}/v2/replica/changes?after={after}", self.server);
        if let Some(u) = upper {
            url.push_str(&format!("&upper={u}"));
        }
        let resp = self
            .http
            .get(&url)
            .bearer_auth(&self.token)
            .header("x-texo-replica-epoch", epoch.to_string())
            .send()
            .await
            .context("Failed to fetch remote sync changes")?;
        let status = resp.status().as_u16();
        let bytes = resp.bytes().await.context("Failed to read remote changes")?;
        let body: Value = serde_json::from_slice(&bytes).context("Invalid remote changes response")?;
        if body["has_more"] == true {
            *self.next_page.lock().unwrap_or_else(|e| e.into_inner()) =
                Some(started + page_budget(bytes.len()));
        }
        Ok((status, body))
    }

    async fn push(&self, epoch: i64, mutations: &[Value]) -> Result<(u16, Value)> {
        let payload = serde_json::to_vec(&json!({ "mutations": mutations }))?;
        let resp = self
            .http
            .post(format!("{}/v2/replica/push", self.server))
            .bearer_auth(&self.token)
            .header("Content-Type", "application/json")
            .header("x-texo-replica-epoch", epoch.to_string())
            .body(payload)
            .send()
            .await
            .context("Failed to push local sync changes")?;
        let status = resp.status().as_u16();
        let bytes = resp.bytes().await.context("Failed to read push receipt")?;
        let body: Value = serde_json::from_slice(&bytes).context("Invalid push receipt")?;
        Ok((status, body))
    }
}

async fn run_replica_sync<T: ReplicaTransport>(
    root: &Path,
    master_key: &[u8],
    transport: &T,
    outcome: &mut SyncOutcome,
) -> Result<()> {
    let mut attempt = 0u32;
    loop {
        match run_replica_sync_once(root, master_key, transport, outcome).await {
            Ok(()) => return Ok(()),
            Err(SyncError::Http(412)) => {
                let policy = texo_layout::sync_scheduler::retry_policy(attempt, Some(412), false);
                if policy["retry"].as_bool() != Some(true) {
                    anyhow::bail!("Remote sync epoch keeps changing (HTTP 412); local data preserved");
                }
                attempt += 1;
            }
            Err(SyncError::Http(code)) => anyhow::bail!("Sync service returned HTTP {code}"),
            Err(SyncError::Other(e)) => return Err(e),
        }
    }
}

enum SyncError {
    Http(u16),
    Other(anyhow::Error),
}

impl From<anyhow::Error> for SyncError {
    fn from(e: anyhow::Error) -> Self {
        Self::Other(e)
    }
}

// A v3 checkpoint consumes exactly one sequence number and removes obsolete
// records. Every new write costs another sequence. Only the append-only Core
// projection may reuse this exact frontier; full vault clients must still rebase.
fn checkpoint_only(meta: &Value, completed: Option<(u64, i64)>, saved: (u64, i64)) -> bool {
    let (cursor, epoch) = saved;
    completed == Some(saved)
        && cursor > 0
        && epoch > 1
        && meta["checkpoints"] == true
        && meta["epoch"].as_i64().and_then(|e| e.checked_sub(1)) == Some(epoch)
        && meta["cursor"].as_u64().and_then(|c| c.checked_sub(1)) == Some(cursor)
}

async fn run_replica_sync_once<T: ReplicaTransport>(
    root: &Path,
    master_key: &[u8],
    transport: &T,
    outcome: &mut SyncOutcome,
) -> std::result::Result<(), SyncError> {
    let (status_code, meta) = transport.state().await?;
    if !(200..300).contains(&status_code) {
        return Err(SyncError::Http(status_code));
    }
    let remote_epoch = meta.get("epoch").and_then(Value::as_i64).unwrap_or(1);
    let (mut cursor, saved_epoch) = texo_layout::host::sync_cursor(root)?;
    if saved_epoch != 0
        && saved_epoch != remote_epoch
        && !checkpoint_only(&meta, outcome.completed, (cursor, saved_epoch))
    {
        // Only commit the new epoch with a successfully applied page.
        cursor = 0;
    }

    let mut upper: Option<u64> = None;

    // Paginated pull loop matching `VaultReplica` (`upper` + `has_more`).
    for _ in 0..64 {
        let (code, body) = transport.changes(cursor, upper, remote_epoch).await?;
        if code == 412 {
            return Err(SyncError::Http(412));
        }
        if !(200..300).contains(&code) {
            return Err(SyncError::Http(code));
        }
        if let Some(hr) = body.get("has_recovery").and_then(Value::as_bool) {
            outcome.has_recovery = Some(hr);
        }
        let next_cursor = body
            .get("nextCursor")
            .or_else(|| body.get("cursor"))
            .and_then(Value::as_u64)
            .unwrap_or(cursor);
        let has_more = body["has_more"].as_bool().unwrap_or(false);
        let page_upper = body["upper"].as_u64();
        if next_cursor < cursor
            || (has_more && next_cursor == cursor)
            || page_upper.zip(upper).is_some_and(|(new, old)| new != old)
            || page_upper
                .or(upper)
                .is_some_and(|u| next_cursor > u || has_more != (next_cursor < u))
        {
            return Err(SyncError::Other(anyhow::anyhow!(
                "Invalid replica page cursor"
            )));
        }
        upper = page_upper.or(upper);
        let mut flat_changes: Vec<Value> = body
            .get("changes")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        if flat_changes.is_empty() {
            if let Some(records) = body.get("records").and_then(Value::as_array) {
                for rec in records {
                    let Some(key) = rec.get("id").and_then(Value::as_str) else {
                        continue;
                    };
                    if let Some(heads) = rec.get("heads").and_then(Value::as_array) {
                        for head in heads {
                            if let Some(box_b64) = head.get("box").and_then(Value::as_str) {
                                flat_changes.push(json!({
                                    "key": key,
                                    "box": box_b64,
                                    "retired": head.get("retired").and_then(Value::as_bool).unwrap_or(false),
                                }));
                            }
                        }
                    }
                }
            }
        }
        if !flat_changes.is_empty() {
            outcome.pulled_any = true;
        }
        let applied = texo_layout::sync_codec::apply_pull(
            root,
            master_key,
            &flat_changes,
            next_cursor,
            remote_epoch,
        )?;
        if applied["changed"].as_bool().unwrap_or(false) {
            outcome.pulled_layout = true;
        }
        outcome.pulled_control_plane |= applied["controlPlaneChanged"] == true;
        cursor = next_cursor;
        outcome.completed = (!has_more && upper == Some(cursor)).then_some((cursor, remote_epoch));
        if !has_more {
            break;
        }
    }

    // Batched push governed by `texo_layout::sync_scheduler::PUSH_BATCH_MAX_EVENTS`.
    for _ in 0..32 {
        let prepared = texo_layout::sync_codec::prepare_push(
            root,
            master_key,
            texo_layout::sync_scheduler::PUSH_BATCH_MAX_EVENTS,
        )?;
        let mutations = prepared["mutations"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        if mutations.is_empty() {
            break;
        }
        let lengths: Vec<usize> = mutations
            .iter()
            .map(|m| m["box"].as_str().map(str::len).unwrap_or(0))
            .collect();
        let batch_len = texo_layout::sync_scheduler::select_push_batch_count(&lengths);
        if batch_len == 0 {
            break;
        }
        let batch = &mutations[..batch_len];
        let (code, receipt) = transport.push(remote_epoch, batch).await?;
        if code == 412 {
            return Err(SyncError::Http(412));
        }
        if !(200..300).contains(&code) {
            return Err(SyncError::Http(code));
        }
        let acked: Vec<String> = receipt["acked"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .filter(|mid| batch.iter().any(|m| m["id"].as_str() == Some(*mid)))
            .filter_map(|mid| prepared["mutationToOp"][mid].as_str().map(str::to_string))
            .collect();
        texo_layout::sync_codec::ack_push(root, &acked)?;
        if acked.len() < batch.len() {
            break;
        }
    }

    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::{Engine as _, engine::general_purpose::STANDARD as B64};

    #[test]
    fn background_failures_back_off_and_multi_page_budget_counts_bytes() {
        let mut retry = BackgroundRetry::default();
        let start = Instant::now();
        assert!(!retry.blocked(start));
        for seconds in [30, 60, 120, 240, 300, 300] {
            retry.failed(start);
            let deadline = start + Duration::from_secs(seconds);
            assert!(retry.blocked(deadline - Duration::from_millis(1)));
            assert!(!retry.blocked(deadline));
        }
        assert_eq!(page_budget(128 * 1024), Duration::from_secs(2));
    }

    #[tokio::test]
    async fn local_wakes_obey_backoff_but_manual_sync_can_retry_immediately() {
        let root = tempfile::tempdir().unwrap();
        let engine = SyncEngine::new(root.path().into(), broadcast::channel(8).0);
        engine.set_failed(None, "offline".into());
        engine.local_control_plane_changed();
        assert_eq!(engine.sync_round(true).await.phase, "failed");
        assert_eq!(engine.sync_now(None).await.phase, "off");
        assert!(!engine.retry.lock().unwrap().blocked(Instant::now()));
    }

    struct CheckpointTransport {
        epoch: i64,
        cursor: u64,
        expected_after: u64,
        stalled: bool,
    }

    impl ReplicaTransport for CheckpointTransport {
        async fn state(&self) -> Result<(u16, Value)> {
            Ok((
                200,
                json!({"epoch":self.epoch,"checkpoints":true,"cursor":self.cursor}),
            ))
        }
        async fn changes(&self, after: u64, _: Option<u64>, epoch: i64) -> Result<(u16, Value)> {
            assert_eq!((after, epoch), (self.expected_after, self.epoch));
            let next = if self.stalled { after } else { self.cursor };
            Ok((
                200,
                json!({"cursor":next,"upper":self.cursor,"has_more":self.stalled,"records":[]}),
            ))
        }
        async fn push(&self, _: i64, _: &[Value]) -> Result<(u16, Value)> {
            panic!("no local mutations should be pushed")
        }
    }

    #[tokio::test]
    async fn only_an_observed_checkpoint_without_writes_reuses_the_core_frontier() {
        let root = tempfile::tempdir().unwrap();
        let engine = SyncEngine::new(root.path().into(), broadcast::channel(8).0);
        let mut creds = AccountCredentials {
            email: "u@example.com".into(),
            server: "https://unused".into(),
            token: "unused".into(),
            master_key: vec![9; 32],
        };
        texo_layout::host::set_sync_cursor(root.path(), 99, 2).unwrap();
        for (epoch, cursor, expected_after) in [
            (3, 100, 0),   // cold start
            (4, 101, 100), // checkpoint only
            (5, 103, 0),   // intervening write
            (7, 105, 0),   // multiple epochs
            (8, 106, 0),   // new key
        ] {
            if epoch == 8 {
                creds.master_key = vec![10; 32];
            }
            let t = CheckpointTransport {
                epoch,
                cursor,
                expected_after,
                stalled: false,
            };
            assert_eq!(engine.sync_with_transport(&creds, &t).await.phase, "idle");
            assert_eq!(
                texo_layout::host::sync_cursor(root.path()).unwrap(),
                (cursor, epoch)
            );
        }
        let t = CheckpointTransport {
            epoch: 9,
            cursor: 109,
            expected_after: 0,
            stalled: true,
        };
        assert_eq!(engine.sync_with_transport(&creds, &t).await.phase, "failed");
        assert_eq!(
            texo_layout::host::sync_cursor(root.path()).unwrap(),
            (106, 8)
        );
    }

    struct MockTransport {
        rkey: String,
        rbox: String,
    }

    impl ReplicaTransport for MockTransport {
        async fn state(&self) -> Result<(u16, Value)> {
            Ok((200, json!({ "epoch": 2, "checkpoints": true })))
        }

        async fn changes(
            &self,
            after: u64,
            _upper: Option<u64>,
            _epoch: i64,
        ) -> Result<(u16, Value)> {
            if after == 0 {
                Ok((
                    200,
                    json!({
                        "cursor": 1,
                        "upper": 1,
                        "has_more": false,
                        "has_recovery": true,
                        "records": [{
                            "id": self.rkey,
                            "heads": [{ "id": "ev-1", "box": self.rbox, "retired": false }]
                        }]
                    }),
                ))
            } else {
                Ok((
                    200,
                    json!({ "cursor": after, "upper": after, "has_more": false, "records": [] }),
                ))
            }
        }

        async fn push(&self, _epoch: i64, mutations: &[Value]) -> Result<(u16, Value)> {
            let ids: Vec<String> = mutations
                .iter()
                .filter_map(|m| m["id"].as_str().map(str::to_string))
                .collect();
            Ok((200, json!({ "acked": ids })))
        }
    }

    #[tokio::test]
    async fn engine_sync_stays_off_without_account_and_broadcasts_on_pull() {
        let dir = tempfile::tempdir().unwrap();
        let (tx, mut rx) = broadcast::channel(16);
        let engine = SyncEngine::new(dir.path().to_path_buf(), tx);
        assert_eq!(engine.status().phase, "off");

        let master = vec![9u8; 32];
        let index_key = texo_crypto::index_key(&master).unwrap();
        let entry_key = texo_crypto::entry_key(&master).unwrap();
        let remote_op = json!({
            "kind": "workspace-operation-v1",
            "id": "eng-remote-op-1",
            "actor": "peer",
            "counter": 1,
            "intent": "edit",
            "changes": [
                { "path": ["folder", "f-sync-1", "workspace"], "value": B64.encode(br#""texo-shared-default""#) },
                { "path": ["folder", "f-sync-1", "name"], "value": B64.encode(br#""SyncedByEngine""#) },
                { "path": ["folder", "f-sync-1", "order"], "value": B64.encode(b"0") },
            ],
        });
        let rkey = texo_layout::sync_codec::canonical_key(index_key.as_slice(), "eng-remote-op-1");
        let rbox = texo_layout::sync_codec::seal_box(
            entry_key.as_slice(),
            &rkey,
            &serde_json::to_vec(&remote_op).unwrap(),
        )
        .unwrap();

        let creds = AccountCredentials {
            email: "u@example.com".into(),
            server: "https://sync.example.com".into(),
            token: "tok".into(),
            master_key: master,
        };
        let transport = MockTransport { rkey, rbox };
        let status = engine.sync_with_transport(&creds, &transport).await;
        assert_eq!(status.phase, "idle");
        assert_eq!(status.account.as_deref(), Some("u@example.com"));
        assert_eq!(status.has_recovery, Some(true));
        assert!(status.last_synced_ms.is_some());

        let mut saw_layout = false;
        let mut saw_vault = false;
        let mut saw_sync_state = false;
        while let Ok(ev) = rx.try_recv() {
            match ev {
                Event::LayoutChanged { .. } => saw_layout = true,
                Event::VaultChanged { .. } => saw_vault = true,
                Event::SyncStateChanged { .. } => saw_sync_state = true,
                _ => {}
            }
        }
        assert!(saw_layout && saw_vault && saw_sync_state);
    }

    fn cp_transport(master: &[u8]) -> MockTransport {
        let index = texo_crypto::index_key(master).unwrap();
        let entry = texo_crypto::entry_key(master).unwrap();
        let op = json!({"kind":"control-plane-op-v1","id":"remote-cp","actor":"peer","counter":5,
            "collection":"task","entity_id":"remote-task","fencing_token":3,"updated_ms":100,
            "fields":{"status":"running","runner_node":"peer"}});
        let rkey =
            texo_layout::control_plane::control_plane_replica_key(index.as_slice(), "remote-cp");
        let rbox = texo_layout::sync_codec::seal_box(
            entry.as_slice(),
            &rkey,
            &serde_json::to_vec(&op).unwrap(),
        )
        .unwrap();
        MockTransport { rkey, rbox }
    }

    #[tokio::test]
    async fn legacy_quota_echo_unblocks_batched_outbox_after_failed_push() {
        let root = tempfile::tempdir().unwrap();
        let master = [8u8; 32];
        texo_layout::control_plane::mutate(
            root.path(),
            &json!({
                "actor":"local","collection":"quota_stop","entity_id":"q",
                "fields":{"reset_at":100,"remaining":31.900000000000006}
            }),
        )
        .unwrap();
        let mut old = texo_layout::control_plane::pending(root.path(), 1)
            .unwrap()
            .remove(0);
        old.fields["remaining"] = json!(31.90000000000001);
        let index = texo_crypto::index_key(&master).unwrap();
        let entry = texo_crypto::entry_key(&master).unwrap();
        let rkey = texo_layout::control_plane::control_plane_replica_key(index.as_slice(), &old.id);
        let rbox = texo_layout::sync_codec::seal_box(
            entry.as_slice(),
            &rkey,
            &serde_json::to_vec(&old).unwrap(),
        )
        .unwrap();
        for n in 0..texo_layout::sync_scheduler::PUSH_BATCH_MAX_EVENTS {
            texo_layout::control_plane::mutate(
                root.path(),
                &json!({
                    "actor":"local","collection":"task","entity_id":"t","fields":{"version":n}
                }),
            )
            .unwrap();
        }
        let failed = FailPush(MockTransport { rkey, rbox });
        assert!(
            run_replica_sync(root.path(), &master, &failed, &mut SyncOutcome::default())
                .await
                .is_err()
        );
        assert_eq!(texo_layout::host::sync_cursor(root.path()).unwrap(), (1, 2));
        assert_eq!(
            texo_layout::control_plane::pending(root.path(), 256)
                .unwrap()
                .len(),
            texo_layout::sync_scheduler::PUSH_BATCH_MAX_EVENTS + 1
        );
        run_replica_sync(root.path(), &master, &failed.0, &mut SyncOutcome::default())
            .await
            .unwrap();
        assert!(
            texo_layout::control_plane::pending(root.path(), 256)
                .unwrap()
                .is_empty()
        );
    }

    #[tokio::test]
    async fn control_plane_pull_applies_and_push_acks_cp_outbox() {
        let root = tempfile::tempdir().unwrap();
        let master = vec![8u8; 32];
        let (tx, mut rx) = broadcast::channel(32);
        let engine = SyncEngine::new(root.path().to_path_buf(), tx);
        texo_layout::control_plane::mutate(
            root.path(),
            &json!({"actor":"local","collection":"escalation",
            "entity_id":"e","fields":{"status":"open"}}),
        )
        .unwrap();
        let transport = cp_transport(&master);
        let creds = AccountCredentials {
            email: "u@example.com".into(),
            server: "https://unused".into(),
            token: "unused".into(),
            master_key: master,
        };
        let status = engine.sync_with_transport(&creds, &transport).await;
        assert_eq!(status.phase, "idle");
        assert!(
            texo_layout::control_plane::pending(root.path(), 256)
                .unwrap()
                .is_empty()
        );
        assert_eq!(
            texo_layout::control_plane::get(root.path(), "task", "remote-task").unwrap()["status"],
            "running"
        );
        let mut vault_events = 0;
        while let Ok(event) = rx.try_recv() {
            match event {
                Event::VaultChanged { .. } => vault_events += 1,
                Event::LayoutChanged { .. } => panic!("CP pull must not announce layout changes"),
                _ => {}
            }
        }
        assert_eq!(vault_events, 1);
        assert_eq!(
            engine.sync_with_transport(&creds, &transport).await.phase,
            "idle"
        );
    }

    struct FailPush(MockTransport);
    impl ReplicaTransport for FailPush {
        async fn state(&self) -> Result<(u16, Value)> {
            self.0.state().await
        }
        async fn changes(
            &self,
            after: u64,
            upper: Option<u64>,
            epoch: i64,
        ) -> Result<(u16, Value)> {
            self.0.changes(after, upper, epoch).await
        }
        async fn push(&self, _epoch: i64, _mutations: &[Value]) -> Result<(u16, Value)> {
            Ok((503, json!({})))
        }
    }

    #[tokio::test]
    async fn failed_cp_push_preserves_pending_and_retry_acks_it() {
        let root = tempfile::tempdir().unwrap();
        let master = [8u8; 32];
        texo_layout::control_plane::mutate(root.path(),&json!({"actor":"n","collection":"task","entity_id":"local","fields":{"status":"queued"}})).unwrap();
        let failed = FailPush(cp_transport(&master));
        assert!(
            run_replica_sync(root.path(), &master, &failed, &mut SyncOutcome::default())
                .await
                .is_err()
        );
        assert_eq!(
            texo_layout::control_plane::pending(root.path(), 256)
                .unwrap()
                .len(),
            1
        );
        let good = cp_transport(&master);
        run_replica_sync(root.path(), &master, &good, &mut SyncOutcome::default())
            .await
            .unwrap();
        assert!(
            texo_layout::control_plane::pending(root.path(), 256)
                .unwrap()
                .is_empty()
        );
    }
    #[tokio::test]
    async fn committed_cp_pull_persists_even_when_following_push_fails() {
        let root = tempfile::tempdir().unwrap();
        let master = vec![8u8; 32];
        let (tx, _rx) = broadcast::channel(32);
        let engine = SyncEngine::new(root.path().to_path_buf(), tx);
        texo_layout::control_plane::mutate(
            root.path(),
            &json!({"actor":"n","collection":"task","entity_id":"local","fields":{}}),
        )
        .unwrap();
        let transport = FailPush(cp_transport(&master));
        let creds = AccountCredentials {
            email: "u@example.com".into(),
            server: "unused".into(),
            token: "unused".into(),
            master_key: master,
        };
        let status = engine.sync_with_transport(&creds, &transport).await;
        assert_eq!(status.phase, "failed");
        assert_eq!(
            texo_layout::control_plane::get(root.path(), "task", "remote-task").unwrap()["status"],
            "running"
        );
        assert_eq!(
            texo_layout::control_plane::pending(root.path(), 64)
                .unwrap()
                .len(),
            1
        );
    }
    #[tokio::test]
    async fn cp_change_event_survives_push_failure_and_local_events_are_monotonic() {
        let root=tempfile::tempdir().unwrap();
        let (tx,mut rx)=broadcast::channel(32);
        let engine=SyncEngine::new(root.path().to_path_buf(),tx);
        engine.local_control_plane_changed();
        engine.local_control_plane_changed();
        let mut seqs=Vec::new();
        while let Ok(event)=rx.try_recv() { if let Event::ControlPlaneChanged{scope,seq}=event { assert_eq!(scope,"control_plane"); seqs.push(seq); } }
        assert_eq!(seqs.len(),2); assert!(seqs[0]<seqs[1]);
        texo_layout::control_plane::mutate(root.path(),&json!({"actor":"local","collection":"task","entity_id":"pending","fields":{"status":"queued"}})).unwrap();
        let creds=AccountCredentials{email:"test@example.test".into(),server:"https://unused".into(),token:"unused".into(),master_key:vec![8;32]};
        let status=engine.sync_with_transport(&creds,&FailPush(cp_transport(&creds.master_key))).await;
        assert_eq!(status.phase,"failed");
        let mut notified=false;
        while let Ok(event)=rx.try_recv() { if let Event::ControlPlaneChanged{seq,..}=event { assert!(seq>*seqs.last().unwrap()); notified=true; } }
        assert!(notified);
        assert_eq!(texo_layout::control_plane::get(root.path(),"task","remote-task").unwrap()["status"],"running");
    }

}
