use super::*;
use crate::lease_client::tests::Cloud;
fn cmd(op: &str, args: Value) -> Command {
    Command {
        v: 1,
        op: op.into(),
        request_id: uuid(),
        args,
    }
}
#[tokio::test]
async fn exclusive_lock_fence_and_network_failure() -> Result<()> {
    let root = tempfile::tempdir()?;
    let cloud = Cloud::default();
    let c = cloud.client();
    let a = json!({"kind":"device","resource_id":"phone","ttl_secs":15});
    assert_eq!(
        command(
            root.path(),
            &c,
            "a",
            &cmd("resource_lock.acquire", a.clone())
        )
        .await?["fencing_token"],
        1
    );
    assert!(
        command(
            root.path(),
            &c,
            "b",
            &cmd("resource_lock.acquire", a.clone())
        )
        .await
        .is_err()
    );
    cloud.advance(15);
    assert_eq!(
        command(
            root.path(),
            &c,
            "b",
            &cmd("resource_lock.acquire", a.clone())
        )
        .await?["fencing_token"],
        2
    );
    let mut stale = a;
    stale["fencing_token"] = json!(1);
    assert!(
        command(root.path(), &c, "a", &cmd("resource_lock.release", stale))
            .await
            .is_err()
    );
    cloud.0.lock().unwrap().fail = true;
    assert!(
        acquire_global_slot(root.path(), Some(&c), "pool", 1, "a", 15)
            .await
            .is_err()
    );
    assert!(
        !texo_layout::host::host_dir(root.path())
            .join("control-plane-ops.sqlite3")
            .exists()
    );
    Ok(())
}
#[tokio::test]
async fn global_slots_cloud_and_local_capacity_and_stale_fences() -> Result<()> {
    let root = tempfile::tempdir()?;
    let cloud = Cloud::default();
    let c = cloud.client();
    for online in [false, true] {
        let client = online.then_some(&c);
        let s = acquire_global_slot(root.path(), client, "pool", 1, "a", 15).await?;
        assert_eq!(s.local, !online);
        assert!(
            acquire_global_slot(root.path(), client, "pool", 1, "b", 15)
                .await
                .is_err()
        );
        let renewed = renew_global_slot(root.path(), client, &s, 30).await?;
        assert!(renewed.expires_at >= s.expires_at);
        release_global_slot(root.path(), client, &s).await?;
        let next = acquire_global_slot(root.path(), client, "pool", 1, "b", 15).await?;
        assert_eq!(next.fencing_token, s.fencing_token + 1);
        assert!(
            renew_global_slot(root.path(), client, &s, 15)
                .await
                .is_err()
        );
    }
    Ok(())
}
#[test]
fn quota_windows_and_lazy_reads() -> Result<()> {
    let root = tempfile::tempdir()?;
    assert_eq!(quota_list(root.path(), false)?, json!([]));
    assert!(!texo_layout::host::host_dir(root.path()).exists());
    let t = now() / 1000;
    quota_sync(
        root.path(),
        "a",
        &json!({"pool_key":"pool","reset_at":t+100,"hard":true,"remaining":30}),
    )?;
    quota_sync(
        root.path(),
        "b",
        &json!({"pool_key":"pool","reset_at":t+200,"hard":false,"remaining":40}),
    )?;
    quota_sync(
        root.path(),
        "b",
        &json!({"pool_key":"pool","reset_at":t+100,"hard":false,"remaining":90}),
    )?;
    assert_eq!(quota_list(root.path(), false)?.as_array().unwrap().len(), 2);
    assert_eq!(
        cp::get(root.path(), "quota_stop", &format!("pool:{}", t + 100))?["hard"],
        true
    );
    Ok(())
}
