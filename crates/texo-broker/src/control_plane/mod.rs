//! Independent, on-demand control-plane primitives. No scheduler or resident loop.
use crate::lease_client::{HttpLeaseTransport, LeaseClient, LeaseError};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};
use texo_proto::control_plane::{
    CONTROL_LIMIT, ControlPlaneCommand as Command, ControlPlaneQuery as Query, valid_id,
};
use texo_storage::rusqlite::{Connection, OptionalExtension, params};
pub(crate) mod dispatcher;
pub(crate) mod ha;
pub(crate) mod locks;
pub(crate) mod tasks;
fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(i64::MAX as u128) as i64
}
fn hash(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}
#[cfg(test)]
fn uuid() -> String {
    texo_proto::creation::Intent::new(None, None).request_id
}
fn fault(code: &str, message: &str) -> anyhow::Error {
    anyhow::anyhow!("{code}: {message}")
}
fn check(ok: bool, code: &str, message: &str) -> Result<()> {
    if ok {
        Ok(())
    } else {
        Err(fault(code, message))
    }
}
fn field<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v[key]
        .as_str()
        .filter(|s| !s.trim().is_empty())
        .with_context(|| format!("missing {key}"))
}
fn client(root: &Path) -> Result<Option<LeaseClient<HttpLeaseTransport>>> {
    match LeaseClient::load(root) {
        Ok(c) => Ok(Some(c)),
        Err(LeaseError::NotLoggedIn) => Ok(None),
        Err(e) => Err(e.into()),
    }
}
fn validate(v: u8, op: &str, args: &Value, size: usize) -> Result<()> {
    ensure!(
        v == 1 && valid_id(op) && (args.is_null() || args.is_object()) && size <= CONTROL_LIMIT,
        "invalid control-plane request"
    );
    Ok(())
}
// Each command owns this nonblocking cross-process reservation across remote calls.
// Never hold a SQLite write transaction across a network await.
struct ReservationGuard(std::fs::File);
impl Drop for ReservationGuard {
    fn drop(&mut self) {
        let _ = rustix::fs::flock(&self.0, rustix::fs::FlockOperation::Unlock);
    }
}
fn reservation(root: &Path) -> Result<ReservationGuard> {
    use std::os::unix::fs::OpenOptionsExt;
    let dir = texo_layout::host::host_dir(root);
    std::fs::create_dir_all(&dir)?;
    let f = std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(dir.join("control-plane-ops.lock"))?;
    rustix::fs::flock(&f, rustix::fs::FlockOperation::NonBlockingLockExclusive)
        .context("control plane busy")?;
    Ok(ReservationGuard(f))
}
fn open(root: &Path) -> Result<Connection> {
    use std::os::unix::fs::OpenOptionsExt;
    let dir = texo_layout::host::host_dir(root);
    std::fs::create_dir_all(&dir)?;
    let path = dir.join("control-plane-ops.sqlite3");
    drop(
        std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .mode(0o600)
            .open(&path)?,
    );
    let db = Connection::open(path)?;
    db.busy_timeout(std::time::Duration::from_secs(5))?;
    db.execute_batch("CREATE TABLE IF NOT EXISTS receipts(account TEXT, id TEXT, fingerprint TEXT NOT NULL, reply TEXT, PRIMARY KEY(account,id));
        CREATE TABLE IF NOT EXISTS local_slots(account TEXT, pool TEXT, slot INTEGER, holder TEXT NOT NULL, fence INTEGER NOT NULL, expires INTEGER NOT NULL, PRIMARY KEY(account,pool,slot));
        CREATE TABLE IF NOT EXISTS dispatch_daily(account TEXT, day TEXT, count INTEGER NOT NULL, PRIMARY KEY(account,day));
        CREATE TABLE IF NOT EXISTS dispatch_reservations(account TEXT, task_id TEXT, fence INTEGER NOT NULL, creation_request_id TEXT NOT NULL, PRIMARY KEY(account,task_id,fence));")?;
    Ok(db)
}

fn utc_day() -> String {
    let date = time::OffsetDateTime::now_utc().date();
    format!("{:04}-{:02}-{:02}", date.year(), u8::from(date.month()), date.day())
}

pub(crate) fn daily_dispatch_count(root: &Path) -> Result<u32> {
    let dir = texo_layout::host::host_dir(root);
    if !dir.join("control-plane-ops.sqlite3").is_file() {
        return Ok(0);
    }
    let account = texo_layout::host::account_fingerprint(root);
    let db = open(root)?;
    let count: Option<i64> = db
        .query_row(
            "SELECT count FROM dispatch_daily WHERE account=?1 AND day=?2",
            params![account, utc_day()],
            |r| r.get(0),
        )
        .optional()?;
    Ok(count.unwrap_or(0).clamp(0, u32::MAX as i64) as u32)
}

pub(crate) fn increment_daily_dispatch(root: &Path) -> Result<u32> {
    let account = texo_layout::host::account_fingerprint(root);
    let day = utc_day();
    let db = open(root)?;
    db.execute(
        "INSERT INTO dispatch_daily(account, day, count) VALUES(?1, ?2, 1)
         ON CONFLICT(account, day) DO UPDATE SET count = count + 1",
        params![account, day],
    )?;
    let count: i64 = db.query_row(
        "SELECT count FROM dispatch_daily WHERE account=?1 AND day=?2",
        params![account, day],
        |r| r.get(0),
    )?;
    Ok(count.clamp(0, u32::MAX as i64) as u32)
}

pub(crate) fn reserve_dispatch_creation(
    root: &Path,
    task_id: &str,
    expected_fence: i64,
) -> Result<String> {
    let account = texo_layout::host::account_fingerprint(root);
    let db = open(root)?;
    if let Some(existing) = db
        .query_row(
            "SELECT creation_request_id FROM dispatch_reservations WHERE account=?1 AND task_id=?2 AND fence=?3",
            params![account, task_id, expected_fence],
            |r| r.get::<_, String>(0),
        )
        .optional()?
    {
        return Ok(existing);
    }
    let id = tasks::dispatch_creation_id(task_id, expected_fence);
    db.execute(
        "INSERT OR IGNORE INTO dispatch_reservations(account, task_id, fence, creation_request_id) VALUES(?1, ?2, ?3, ?4)",
        params![account, task_id, expected_fence, id],
    )?;
    let stored: String = db.query_row(
        "SELECT creation_request_id FROM dispatch_reservations WHERE account=?1 AND task_id=?2 AND fence=?3",
        params![account, task_id, expected_fence],
        |r| r.get(0),
    )?;
    Ok(stored)
}

pub(crate) fn pending_dispatch_reservations(root: &Path) -> Result<Vec<(String, i64, String)>> {
    let dir = texo_layout::host::host_dir(root);
    if !dir.join("control-plane-ops.sqlite3").is_file() {
        return Ok(Vec::new());
    }
    let account = texo_layout::host::account_fingerprint(root);
    let db = open(root)?;
    let mut stmt = db.prepare(
        "SELECT task_id, fence, creation_request_id FROM dispatch_reservations WHERE account=?1",
    )?;
    let rows = stmt
        .query_map(params![account], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
        .collect::<std::result::Result<Vec<_>, _>>()?;
    Ok(rows)
}

pub(crate) fn clear_dispatch_reservation(root: &Path, task_id: &str, fence: i64) -> Result<()> {
    let dir = texo_layout::host::host_dir(root);
    if !dir.join("control-plane-ops.sqlite3").is_file() {
        return Ok(());
    }
    let account = texo_layout::host::account_fingerprint(root);
    let db = open(root)?;
    db.execute(
        "DELETE FROM dispatch_reservations WHERE account=?1 AND task_id=?2 AND fence=?3",
        params![account, task_id, fence],
    )?;
    Ok(())
}
pub(crate) async fn query(root: &Path, node: &str, q: &Query) -> Result<Value> {
    validate(q.v, &q.op, &q.args, serde_json::to_vec(q)?.len())?;
    match q.op.as_str() {
        "task.get" | "task.list" | "task.summary" | "approval.list" => {
            tasks::query(root, &q.op, &q.args)
        }
        "checkpoint.get" => ha::checkpoint_get(root, field(&q.args, "task_id")?),
        "resource_lock.list" => locks::list(root, q.args["all"] == true),
        "quota_stop.list" => locks::quota_list(root, q.args["all"] == true),
        "ha.status" => {
            let Some(c) = client(root)? else {
                return Ok(serde_json::to_value(ha::HaRole::LocalOnly)?);
            };
            let scope = q.args["scope_id"].as_str().unwrap_or("global");
            let status = c.status(&[c.key("ha_leader", scope)]).await?;
            let s = &status[0];
            let role = if s.active && s.holder_id.as_deref() == Some(node) {
                ha::HaRole::Leader {
                    fencing_token: s.fencing_token,
                    expires_at: s.expires_at,
                }
            } else {
                ha::HaRole::Standby {
                    leader_node: s.holder_id.clone(),
                    fencing_token: s.fencing_token,
                    expires_at: s.expires_at,
                }
            };
            Ok(serde_json::to_value(role)?)
        }
        _ => Err(fault("invalid", "unknown query")),
    }
}
pub(crate) async fn command(root: &Path, node: &str, c: &Command) -> Result<Value> {
    validate(c.v, &c.op, &c.args, serde_json::to_vec(c)?.len())?;
    ensure!(valid_id(&c.request_id), "invalid request_id");
    let _guard = reservation(root)?;
    let account = texo_layout::host::account_fingerprint(root);
    let db = open(root)?;
    let fp = hash(&serde_json::to_vec(c)?);
    let old: Option<(String, Option<String>)> = db
        .query_row(
            "SELECT fingerprint,reply FROM receipts WHERE account=?1 AND id=?2",
            params![account, c.request_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    if let Some((prior, reply)) = old {
        ensure!(prior == fp, "request_id reused for different intent");
        if let Some(reply) = reply {
            return Ok(serde_json::from_str(&reply)?);
        }
        // Task operations have their own durable receipt and release-only recovery.
        ensure!(
            c.op.starts_with("task."),
            "needs_attention: prior command outcome unknown; reconcile before retrying"
        );
    } else {
        db.execute(
            "INSERT INTO receipts VALUES(?1,?2,?3,NULL)",
            params![account, c.request_id, fp],
        )?;
    }
    let result = dispatch(root, node, c).await?;
    db.execute(
        "UPDATE receipts SET reply=?3 WHERE account=?1 AND id=?2",
        params![account, c.request_id, serde_json::to_string(&result)?],
    )?;
    Ok(result)
}
async fn dispatch(root: &Path, node: &str, c: &Command) -> Result<Value> {
    if c.op.starts_with("task.") || c.op.starts_with("approval.") {
        return tasks::command(root, node, c).await;
    }
    if c.op == "quota_stop.sync" {
        return locks::quota_sync(root, node, &c.args);
    }
    let client = client(root)?;
    if c.op == "ha.tick" {
        return Ok(serde_json::to_value(
            ha::ha_tick(
                root,
                client.as_ref(),
                c.args["scope_id"].as_str().unwrap_or("global"),
                node,
                60,
            )
            .await?,
        )?);
    }
    let client = client.context("sync login required")?;
    match c.op.as_str() {
        "resource_lock.acquire" | "resource_lock.renew" | "resource_lock.release" => {
            locks::command(root, &client, node, c).await
        }
        "ha.step_down" => Ok(
            json!({"released":ha::step_down(root,&client,c.args["scope_id"].as_str().unwrap_or("global"),node).await?}),
        ),
        "checkpoint.publish" => {
            ha::checkpoint_publish(
                root,
                &client,
                field(&c.args, "task_id")?,
                node,
                serde_json::from_value(c.args["checkpoint"].clone())?,
                c.args["release"] != false,
            )
            .await
        }
        "checkpoint.resume_remote" => {
            ha::checkpoint_resume_remote(
                root,
                &client,
                field(&c.args, "task_id")?,
                node,
                &c.request_id,
            )
            .await
        }
        _ => Err(fault("invalid", "unknown command")),
    }
}
