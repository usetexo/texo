//! On-demand authority only; online errors never fall back to local slots.
use super::*;
use crate::lease_client::{LeaseClient, LeaseGrant, LeaseTransport};
use texo_layout::control_plane as cp;
fn resource(kind: &str, id: &str) -> Result<String> {
    ensure!(
        matches!(kind, "release" | "device" | "browser_profile" | "custom") && valid_id(id),
        "invalid resource"
    );
    Ok(format!("{kind}:{id}"))
}
fn ttl(args: &Value) -> Result<i64> {
    let n = args
        .get("ttl_secs")
        .map(|v| v.as_i64().context("invalid TTL"))
        .transpose()?
        .unwrap_or(180);
    ensure!((15..=600).contains(&n), "TTL must be 15..600 seconds");
    Ok(n)
}
fn fence(args: &Value) -> Result<i64> {
    args["fencing_token"]
        .as_i64()
        .filter(|n| *n > 0)
        .context("positive fence required")
}
fn acquired(grant: LeaseGrant) -> Result<(i64, i64)> {
    match grant {
        LeaseGrant::Acquired {
            fencing_token,
            expires_at,
            ..
        } => Ok((fencing_token, expires_at)),
        _ => Err(fault("lease_conflict", "lease held, expired or preempted")),
    }
}
pub fn list(root: &Path, all: bool) -> Result<Value> {
    let rows = cp::list(root, "resource_lock", None, None)?;
    Ok(json!(
        rows.as_array()
            .into_iter()
            .flatten()
            .filter(|v| all || v["expires_ms"].as_i64().unwrap_or(0) > now())
            .collect::<Vec<_>>()
    ))
}
pub fn quota_list(root: &Path, all: bool) -> Result<Value> {
    let rows = cp::list(root, "quota_stop", None, None)?;
    Ok(json!(
        rows.as_array()
            .into_iter()
            .flatten()
            .filter(|v| all || v["reset_at"].as_i64().unwrap_or(0) > now() / 1000)
            .collect::<Vec<_>>()
    ))
}
pub fn quota_sync(root: &Path, node: &str, args: &Value) -> Result<Value> {
    let pool = field(args, "pool_key")?;
    ensure!(valid_id(pool), "invalid pool");
    let reset = args["reset_at"]
        .as_i64()
        .filter(|n| *n > now() / 1000)
        .context("future quota reset required")?;
    ensure!(
        args["hard"].is_boolean()
            && (args["remaining"].is_null()
                || args["remaining"]
                    .as_f64()
                    .is_some_and(|v| v.is_finite() && (0.0..=100.0).contains(&v))),
        "invalid quota observation"
    );
    // Separate reset identities preserve overlapping 5h and 7d stops.
    let fields =
        json!({"pool_key":pool,"reset_at":reset,"hard":args["hard"],"remaining":args["remaining"]});
    Ok(cp::mutate(root,&json!({"actor":node,"collection":"quota_stop","entity_id":format!("{pool}:{reset}"),"fields":fields}))?["entity"].clone())
}
pub async fn command<T: LeaseTransport>(
    root: &Path,
    c: &LeaseClient<T>,
    node: &str,
    cmd: &Command,
) -> Result<Value> {
    let a = &cmd.args;
    let kind = field(a, "kind")?;
    let id = resource(kind, field(a, "resource_id")?)?;
    let session = a["session_id"].as_str().unwrap_or("control");
    ensure!(valid_id(session), "invalid session");
    let holder = hash(format!("resource-lock\n{node}\n{session}").as_bytes());
    let (token, expires) = match cmd.op.as_str() {
        "resource_lock.acquire" => {
            acquired(c.claim("resource_lock", &id, &holder, ttl(a)?).await?)?
        }
        "resource_lock.renew" => acquired(
            c.renew("resource_lock", &id, &holder, fence(a)?, ttl(a)?)
                .await?,
        )?,
        "resource_lock.release" => {
            let f = fence(a)?;
            ensure!(
                c.release("resource_lock", &id, &holder, f).await?,
                "lease_conflict"
            );
            (f, 0)
        }
        _ => anyhow::bail!("invalid lock operation"),
    };
    let expiry = expires.checked_mul(1000).context("expiry overflow")?;
    let fields = json!({"kind":kind,"resource_id":a["resource_id"],"holder_node":if expiry==0 {""}else{node},"session_id":if expiry==0 {""}else{session},"expires_ms":expiry,"reason":a["reason"]});
    let result=cp::mutate(root,&json!({"actor":node,"collection":"resource_lock","entity_id":id,"fencing_token":token,"fields":fields}))?["entity"].clone();
    ensure!(
        result["fencing_token"] == token && result["expires_ms"] == expiry,
        "lease projection conflicts with authority"
    );
    Ok(result)
}
#[cfg(test)]
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct GlobalSlot {
    pub pool_id: String,
    pub slot_index: u32,
    pub fencing_token: i64,
    pub expires_at: i64,
    pub holder_id: String,
    pub local: bool,
}
#[cfg(test)]
pub async fn acquire_global_slot<T: LeaseTransport>(
    root: &Path,
    client: Option<&LeaseClient<T>>,
    pool: &str,
    capacity: u32,
    holder: &str,
    seconds: i64,
) -> Result<GlobalSlot> {
    ensure!(
        valid_id(pool)
            && valid_id(holder)
            && (1..=1024).contains(&capacity)
            && (15..=600).contains(&seconds),
        "invalid slot request"
    );
    if let Some(c) = client {
        for i in 0..capacity {
            match c
                .claim("concurrency_slot", &format!("{pool}:{i}"), holder, seconds)
                .await?
            {
                LeaseGrant::Acquired {
                    fencing_token,
                    expires_at,
                    ..
                } => {
                    return Ok(GlobalSlot {
                        pool_id: pool.into(),
                        slot_index: i,
                        fencing_token,
                        expires_at,
                        holder_id: holder.into(),
                        local: false,
                    });
                }
                LeaseGrant::HeldByOther { .. } => continue,
                _ => anyhow::bail!("lease_conflict"),
            }
        }
        anyhow::bail!("capacity_reached");
    }
    let _guard = reservation(root)?;
    let mut db = open(root)?;
    let tx =
        db.transaction_with_behavior(texo_storage::rusqlite::TransactionBehavior::Immediate)?;
    let account = texo_layout::host::account_fingerprint(root);
    let time = now() / 1000;
    for i in 0..capacity {
        let old:Option<(String,i64,i64)>=tx.query_row("SELECT holder,fence,expires FROM local_slots WHERE account=?1 AND pool=?2 AND slot=?3",params![account,pool,i],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).optional()?;
        if old
            .as_ref()
            .is_some_and(|(h, _, e)| *e > time && h != holder)
        {
            continue;
        }
        let token = match old {
            Some((_, f, e)) if e > time => f,
            Some((_, f, _)) => f.checked_add(1).context("fence exhausted")?,
            None => 1,
        };
        let expires = time + seconds;
        tx.execute("INSERT INTO local_slots VALUES(?1,?2,?3,?4,?5,?6) ON CONFLICT(account,pool,slot) DO UPDATE SET holder=excluded.holder,fence=excluded.fence,expires=excluded.expires",params![account,pool,i,holder,token,expires])?;
        tx.commit()?;
        return Ok(GlobalSlot {
            pool_id: pool.into(),
            slot_index: i,
            fencing_token: token,
            expires_at: expires,
            holder_id: holder.into(),
            local: true,
        });
    }
    anyhow::bail!("capacity_reached")
}
#[cfg(test)]
async fn change_slot<T: LeaseTransport>(
    root: &Path,
    client: Option<&LeaseClient<T>>,
    slot: &GlobalSlot,
    seconds: Option<i64>,
) -> Result<GlobalSlot> {
    ensure!(
        valid_id(&slot.pool_id)
            && valid_id(&slot.holder_id)
            && slot.fencing_token > 0
            && seconds.is_none_or(|n| (15..=600).contains(&n)),
        "invalid slot"
    );
    let expiry = if slot.local {
        let _guard = reservation(root)?;
        let db = open(root)?;
        let account = texo_layout::host::account_fingerprint(root);
        let expiry = seconds.map_or(0, |s| now() / 1000 + s);
        let count=db.execute("UPDATE local_slots SET expires=?6 WHERE account=?1 AND pool=?2 AND slot=?3 AND holder=?4 AND fence=?5 AND expires>?7",params![account,slot.pool_id,slot.slot_index,slot.holder_id,slot.fencing_token,expiry,now()/1000])?;
        ensure!(count == 1, "lease_conflict");
        expiry
    } else {
        let c = client.context("online slot requires sync")?;
        let id = format!("{}:{}", slot.pool_id, slot.slot_index);
        if let Some(s) = seconds {
            acquired(
                c.renew(
                    "concurrency_slot",
                    &id,
                    &slot.holder_id,
                    slot.fencing_token,
                    s,
                )
                .await?,
            )?
            .1
        } else {
            ensure!(
                c.release("concurrency_slot", &id, &slot.holder_id, slot.fencing_token)
                    .await?,
                "lease_conflict"
            );
            0
        }
    };
    Ok(GlobalSlot {
        expires_at: expiry,
        ..slot.clone()
    })
}
#[cfg(test)]
pub async fn renew_global_slot<T: LeaseTransport>(
    root: &Path,
    client: Option<&LeaseClient<T>>,
    slot: &GlobalSlot,
    seconds: i64,
) -> Result<GlobalSlot> {
    change_slot(root, client, slot, Some(seconds)).await
}
#[cfg(test)]
pub async fn release_global_slot<T: LeaseTransport>(
    root: &Path,
    client: Option<&LeaseClient<T>>,
    slot: &GlobalSlot,
) -> Result<()> {
    change_slot(root, client, slot, None).await.map(|_| ())
}
#[cfg(test)]
#[path = "locks_tests.rs"]
mod tests;
