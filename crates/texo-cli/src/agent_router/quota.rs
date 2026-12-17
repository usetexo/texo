//! Admission is evaluated by entitlement, across every machine reporting it.
use super::*;
use texo_storage::rusqlite::Connection;

pub(super) fn independent(p: &Probe) -> Option<&str> {
    let q = p.quota.as_ref()?;
    p.pool_evidence
        .as_ref()
        .filter(|e| p.agent == "antigravity" && e.valid(&q.account))
        .map(|e| e.entitlement_digest.as_str())
}
pub(super) fn pool(p: &Probe) -> Option<&str> {
    independent(p).or_else(|| p.quota.as_ref().map(|q| q.account.as_str()))
}
fn both_windows(q: &Quota) -> bool {
    q.windows
        .iter()
        .any(|w| w.id == "five_hour" || w.duration_minutes == Some(300))
        && q.windows
            .iter()
            .any(|w| w.id == "seven_day" || w.duration_minutes == Some(10080))
}
fn subscription_window(w: &Window) -> bool {
    matches!(w.id.as_str(), "five_hour" | "seven_day")
        || matches!(w.duration_minutes, Some(300 | 10080))
}
pub(super) fn quota_reason(
    p: &Probe,
    probes: &[Probe],
    restricted: bool,
    ttl: u64,
    time: u64,
    pause: u8,
    hard: u8,
) -> Option<&'static str> {
    let Some(key) = pool(p) else {
        return Some("quota_unknown");
    };
    if p.checked_at > time + 5 || time.saturating_sub(p.checked_at) > ttl {
        return Some("quota_stale");
    }
    let mut reason = None;
    for peer in probes.iter().filter(|q| pool(q) == Some(key)) {
        if time.saturating_sub(peer.checked_at) > ttl || peer.checked_at > time + 5 {
            continue;
        }
        let q = peer.quota.as_ref()?;
        if q.windows.iter().any(|w| w.resets_at <= time) {
            reason = Some("quota_stale");
            continue;
        }
        let Some(remaining) = peer.quota_remaining(time) else {
            reason = Some("quota_unknown");
            continue;
        };
        let restricted = restricted || peer.agent == "claude";
        let windows_remaining = q
            .windows
            .iter()
            .filter(|w| subscription_window(w))
            .map(|w| w.remaining)
            .reduce(f64::min);
        if restricted && windows_remaining.is_some_and(|r| r <= f64::from(100 - hard)) {
            return Some("quota_hard_stop");
        }
        if restricted && !both_windows(q) {
            reason = Some("quota_unknown");
            continue;
        }
        if restricted && windows_remaining.is_some_and(|r| r <= f64::from(100 - pause)) {
            reason = reason.or(Some("quota_paused"));
        }
        if remaining < 20. {
            reason = reason.or(Some("quota_blocked"));
        }
    }
    reason
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Stop {
    pool: String,
    reset: u64,
    hard: bool,
    #[serde(default)]
    remaining: Option<f64>,
    #[serde(default)]
    stopped: bool,
}
/// A later failed poll (or a lower reading from another host) cannot erase a
/// positive stop observation before that window resets.
pub(super) fn record_minimum(
    db: &Connection,
    probes: &[Probe],
    time: u64,
    minimum: f64,
) -> Result<Vec<(Stop, String)>> {
    record_at(db, probes, time, 60, 70, minimum)
}
pub(super) fn record_stops(
    db: &Connection,
    probes: &[Probe],
    time: u64,
) -> Result<Vec<(Stop, String)>> {
    record_at(db, probes, time, 60, 70, 20.)
}
#[cfg(test)]
pub(super) fn record_gate_stops(
    root: &Path,
    db: &Connection,
    probes: &[Probe],
    time: u64,
    pause: u8,
    hard: u8,
) -> Result<()> {
    if pause >= 60 && hard >= 70 {
        return Ok(());
    }
    let observed = record_at(db, probes, time, pause.min(60), hard.min(70), 20.)?;
    sync_observations(root, &observed, time)
}
fn record_at(
    db: &Connection,
    probes: &[Probe],
    time: u64,
    pause: u8,
    hard: u8,
    minimum: f64,
) -> Result<Vec<(Stop, String)>> {
    let mut observed = Vec::new();
    db.execute(
        "DELETE FROM records WHERE collection='control_plane_quota_stops' AND position<?1",
        [time.saturating_sub(MAX_AGE) as i64],
    )?;
    for p in probes {
        let Some(key) = pool(p) else { continue };
        if p.checked_at > time + 5 || time.saturating_sub(p.checked_at) > MAX_AGE {
            continue;
        }
        let q = p.quota.as_ref().context("quota")?;
        if q.account.len() != 64 || !q.account.bytes().all(|c| c.is_ascii_hexdigit()) {
            continue;
        }
        let restricted = p.agent == "claude";
        for w in q.windows.iter().filter(|w| {
            w.resets_at > time
                && w.remaining.is_finite()
                && (0.0..=100.0).contains(&w.remaining)
                && (subscription_window(w) || w.remaining < minimum)
        }) {
            let id = digest(&serde_json::to_vec(&(key, &w.id, w.resets_at))?);
            let previous = get(db, "control_plane_quota_stops", &id)?
                .map(|b| serde_json::from_slice::<Stop>(&b))
                .transpose()?;
            let stop = Stop {
                pool: key.into(),
                reset: w.resets_at,
                remaining: Some(previous.as_ref().map_or(w.remaining, |s| {
                    s.remaining
                        .unwrap_or(if s.hard { 30. } else { 40. })
                        .min(w.remaining)
                })),
                stopped: (restricted && w.remaining <= f64::from(100 - pause))
                    || w.remaining < minimum
                    || previous.as_ref().is_some_and(|s| {
                        s.stopped
                            || s.hard
                            || s.remaining.is_some_and(|r| r <= f64::from(100 - pause))
                    }),
                hard: restricted && w.remaining <= f64::from(100 - hard)
                    || previous.is_some_and(|s| s.hard),
            };
            put(
                db,
                "control_plane_quota_stops",
                &id,
                &serde_json::to_vec(&stop)?,
                w.resets_at.try_into()?,
            )?;
            if stop.stopped {
                observed.push((stop, p.machine.clone()));
            }
        }
    }
    Ok(observed)
}
pub(super) fn sync_observations(root: &Path, observed: &[(Stop, String)], time: u64) -> Result<()> {
    for (stop, observer) in observed {
        sync_stop(root, stop, observer, time)?;
    }
    Ok(())
}
// Reads stay lazy: no credentials, database, network client or resident state
// are created for installations that have never used the control plane.
fn sync_enabled(root: &Path) -> Result<bool> {
    let bytes = match std::fs::read(root.join("sync-account.json")) {
        Ok(bytes) => bytes,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error.into()),
    };
    let value: Value = serde_json::from_slice(&bytes)?;
    Ok(["email", "token"]
        .iter()
        .all(|k| value[k].as_str().is_some_and(|s| !s.trim().is_empty())))
}
fn sync_stop(root: &Path, stop: &Stop, observer: &str, time: u64) -> Result<()> {
    if !sync_enabled(root)? {
        return Ok(());
    }
    let fields = json!({"pool_key":stop.pool,"reset_at":stop.reset,"hard":stop.hard,
        "remaining":stop.remaining,"observed_by":observer,"observed_at_ms":time.saturating_mul(1000)});
    // Keep the required pool projection, plus a window identity. The Wave 1
    // projection intentionally prefers newer reset_at; a weekly pause must not
    // hide a still-active five-hour hard stop, in either delivery order.
    for id in [stop.pool.clone(), format!("{}:{}", stop.pool, stop.reset)] {
        let old = texo_layout::control_plane::get(root, "quota_stop", &id)?;
        if old["reset_at"].as_u64() == Some(stop.reset)
            && (old["hard"] == true || !stop.hard)
            && old["remaining"]
                .as_f64()
                .is_some_and(|r| stop.remaining.is_none_or(|next| r <= next))
        {
            continue;
        }
        texo_layout::control_plane::mutate(
            root,
            &json!({"actor":observer,
            "collection":"quota_stop","entity_id":id,"fields":fields}),
        )?;
    }
    Ok(())
}
pub(super) fn active_stops(root: &Path, db: &Connection, time: u64) -> Result<Vec<Stop>> {
    let mut stops: Vec<Stop> = rows(db, "control_plane_quota_stops")?
        .into_iter()
        .map(|(_, b)| serde_json::from_slice(&b))
        .collect::<std::result::Result<_, _>>()?;
    if !texo_layout::host::host_dir(root)
        .join("control-plane.sqlite3")
        .is_file()
        || !sync_enabled(root)?
    {
        return Ok(stops);
    }
    for value in texo_layout::control_plane::list(root, "quota_stop", None, None)?
        .as_array()
        .into_iter()
        .flatten()
    {
        let (Some(pool), Some(reset)) = (value["pool_key"].as_str(), value["reset_at"].as_u64())
        else {
            continue;
        };
        if reset > time {
            stops.push(Stop {
                pool: pool.into(),
                reset,
                hard: value["hard"] == true,
                remaining: value["remaining"].as_f64(),
                stopped: true,
            });
        }
    }
    Ok(stops)
}
#[cfg(test)]
pub(super) fn sync_local(root: &Path) -> Result<Value> {
    if !sync_enabled(root)? {
        return Ok(json!({"synced":false,"reason":"sync_unavailable"}));
    }
    let db = resources_store(root)?;
    let time = now();
    let stops = active_stops(root, db.connection(), time)?;
    let observer = texo_proto::paths::machine_id().unwrap_or_else(|| "quota-router".into());
    let mut count = 0;
    for stop in stops.iter().filter(|s| {
        s.reset > time && (s.stopped || s.hard || s.remaining.is_some_and(|r| r <= 40.))
    }) {
        sync_stop(root, stop, &observer, time)?;
        count += 1;
    }
    Ok(json!({"synced":true,"count":count}))
}
pub(super) fn held(
    stops: &[Stop],
    p: &Probe,
    time: u64,
    pause: u8,
    hard: u8,
) -> Option<(&'static str, u64)> {
    let key = pool(p)?;
    let mut reason = None;
    let mut reset = 0;
    for s in stops
        .iter()
        .filter(|s| s.pool == key && (s.reset > time || s.reset > p.checked_at))
    {
        let remaining = s.remaining.unwrap_or(if s.hard { 30. } else { 40. });
        if remaining > f64::from(100 - pause) && remaining >= 20. && !s.hard && !s.stopped {
            continue;
        }
        reset = reset.max(s.reset);
        reason = Some(
            if s.reset > time && (s.hard || remaining <= f64::from(100 - hard)) {
                "quota_hard_stop"
            } else if let Some(prior) = reason {
                prior
            } else if s.reset <= time {
                "quota_stale"
            } else {
                "quota_paused"
            },
        );
    }
    reason.map(|r| (r, reset))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn record(root: &Path, db: &mut Store, probes: &[Probe], time: u64) -> Result<()> {
        let stops = db.transaction(|tx| record_stops(tx, probes, time))?;
        sync_observations(root, &stops, time)
    }
    #[test]
    fn stopped_pool_survives_a_missing_report_and_requires_a_post_reset_sample() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let mut db = Store::open(&dir.path().join("resources.sqlite3"), "test")?;
        let t = 1_800_000_000;
        let mut p = Probe::unavailable("first".into(), "/task".into(), "fixture");
        p.agent = "claude".into();
        p.checked_at = t;
        p.quota = Some(Quota {
            account: "a".repeat(64),
            windows: vec![
                Window {
                    id: "five_hour".into(),
                    remaining: 29.9,
                    resets_at: t + 100,
                    duration_minutes: Some(300),
                    label: None,
                },
                Window {
                    id: "seven_day".into(),
                    remaining: 88.,
                    resets_at: t + 800,
                    duration_minutes: Some(10080),
                    label: None,
                },
            ],
        });
        record(dir.path(), &mut db, &[p.clone()], t)?;
        p.machine = "second".into();
        p.quota.as_mut().unwrap().windows[0].remaining = 90.;
        let stops = rows(db.connection(), "control_plane_quota_stops")?
            .into_iter()
            .map(|(_, b)| serde_json::from_slice(&b))
            .collect::<std::result::Result<Vec<_>, _>>()?;
        assert_eq!(
            held(&stops, &p, t + 80, 60, 70),
            Some(("quota_hard_stop", t + 100))
        );
        assert_eq!(
            held(&stops, &p, t + 100, 60, 70),
            Some(("quota_stale", t + 100))
        );
        p.checked_at = t + 101;
        p.quota.as_mut().unwrap().windows[0].resets_at = t + 300;
        assert_eq!(held(&stops, &p, t + 101, 60, 70), None);
        assert_eq!(
            quota_reason(&p, &[p.clone()], true, 60, t + 101, 60, 70),
            None
        );
        Ok(())
    }
    fn probe(time: u64, remaining: f64) -> Probe {
        let mut p = Probe::unavailable("node-a".into(), "/task".into(), "fixture");
        p.agent = "claude".into();
        p.checked_at = time;
        p.quota = Some(Quota {
            account: "b".repeat(64),
            windows: vec![
                Window {
                    id: "five_hour".into(),
                    remaining,
                    resets_at: time + 100,
                    duration_minutes: Some(300),
                    label: None,
                },
                Window {
                    id: "seven_day".into(),
                    remaining: 90.,
                    resets_at: time + 1000,
                    duration_minutes: Some(10080),
                    label: None,
                },
            ],
        });
        p
    }
    fn login(root: &Path) -> Result<()> {
        std::fs::write(
            root.join("sync-account.json"),
            br#"{"email":"fixture@example.test","token":"fixture"}"#,
        )?;
        Ok(())
    }
    fn transfer(a: &Path, b: &Path) -> Result<()> {
        let packet = texo_layout::sync_codec::prepare_push(a, &[11; 32], 256)?;
        let changes = packet["mutations"].as_array().context("mutations")?;
        let receipt = texo_layout::sync_codec::apply_pull(b, &[11; 32], changes, 1, 1)?;
        assert!(receipt["controlPlanePulled"].as_u64().unwrap() > 0);
        Ok(())
    }
    #[test]
    fn e2ee_remote_stop_blocks_optimistic_and_unknown_until_reset() -> Result<()> {
        let time = 1_800_000_000;
        for (remaining, reason) in [(40., "quota_paused"), (30., "quota_hard_stop")] {
            let a = tempfile::tempdir()?;
            let b = tempfile::tempdir()?;
            login(a.path())?;
            login(b.path())?;
            let mut da = Store::open(&a.path().join("agent-resources.sqlite3"), "a")?;
            let mut db = Store::open(&b.path().join("agent-resources.sqlite3"), "b")?;
            let p = probe(time, remaining);
            record(a.path(), &mut da, &[p.clone()], time)?;
            let entity =
                texo_layout::control_plane::get(a.path(), "quota_stop", pool(&p).unwrap())?;
            assert_eq!(entity["reset_at"], time + 100);
            assert_eq!(entity["observed_by"], "node-a");
            transfer(a.path(), b.path())?;
            let mut optimistic = probe(time, 90.);
            optimistic.machine = "node-b".into();
            record(b.path(), &mut db, &[optimistic.clone()], time)?;
            let stops = active_stops(b.path(), db.connection(), time + 1)?;
            assert_eq!(
                held(&stops, &optimistic, time + 1, 60, 70),
                Some((reason, time + 100))
            );
            optimistic.quota.as_mut().unwrap().windows.clear();
            assert_eq!(
                held(&stops, &optimistic, time + 1, 60, 70),
                Some((reason, time + 100))
            );
            // Real encrypted, optimistic and unknown remote observations also
            // cannot clear the conservative projection in this window.
            let fields =
                json!({"pool_key":pool(&p),"reset_at":time+100,"hard":false,"remaining":90});
            texo_layout::control_plane::mutate(
                b.path(),
                &json!({"actor":"node-b","collection":"quota_stop","entity_id":pool(&p),"fields":fields}),
            )?;
            texo_layout::control_plane::mutate(
                b.path(),
                &json!({"actor":"node-b","collection":"quota_stop","entity_id":pool(&p),"fields":{"reset_at":time+100,"remaining":null}}),
            )?;
            transfer(b.path(), a.path())?;
            assert_eq!(
                held(
                    &active_stops(a.path(), da.connection(), time + 1)?,
                    &p,
                    time + 1,
                    60,
                    70
                ),
                Some((reason, time + 100))
            );
            let fresh = probe(time + 101, 90.);
            assert_eq!(
                held(
                    &active_stops(b.path(), db.connection(), time + 101)?,
                    &fresh,
                    time + 101,
                    60,
                    70
                ),
                None
            );
            assert_eq!(
                quota_reason(&fresh, &[fresh.clone()], true, 60, time + 101, 60, 70),
                None
            );
        }
        Ok(())
    }
    #[test]
    fn overlapping_windows_cannot_hide_hard_stop_in_either_delivery_order() -> Result<()> {
        let time = 1_800_000_000;
        let a = tempfile::tempdir()?;
        let b = tempfile::tempdir()?;
        for dir in [&a, &b] {
            login(dir.path())?;
        }
        let mut da = Store::open(&a.path().join("agent-resources.sqlite3"), "a")?;
        let mut db = Store::open(&b.path().join("agent-resources.sqlite3"), "b")?;
        let hard = probe(time, 30.);
        let mut weekly = probe(time, 90.);
        weekly.quota.as_mut().unwrap().windows[1].remaining = 40.;
        record(a.path(), &mut da, &[hard.clone()], time)?;
        record(b.path(), &mut db, &[weekly.clone()], time)?;
        for (first, second) in [(a.path(), b.path()), (b.path(), a.path())] {
            let c = tempfile::tempdir()?;
            login(c.path())?;
            let dc = Store::open(&c.path().join("agent-resources.sqlite3"), "c")?;
            transfer(first, c.path())?;
            transfer(second, c.path())?;
            assert_eq!(
                held(
                    &active_stops(c.path(), dc.connection(), time + 1)?,
                    &weekly,
                    time + 1,
                    60,
                    70
                )
                .unwrap()
                .0,
                "quota_hard_stop"
            );
            let fresh = probe(time + 101, 90.);
            assert_eq!(
                held(
                    &active_stops(c.path(), dc.connection(), time + 101)?,
                    &fresh,
                    time + 101,
                    60,
                    70
                ),
                Some(("quota_paused", time + 1000))
            );
        }
        Ok(())
    }
    #[test]
    fn no_sync_login_keeps_local_behavior_and_no_control_plane_database() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let mut db = Store::open(&dir.path().join("agent-resources.sqlite3"), "test")?;
        let p = probe(1_800_000_000, 30.);
        record(dir.path(), &mut db, &[p.clone()], p.checked_at)?;
        assert_eq!(
            held(
                &active_stops(dir.path(), db.connection(), p.checked_at)?,
                &p,
                p.checked_at,
                60,
                70
            )
            .unwrap()
            .0,
            "quota_hard_stop"
        );
        assert!(!dir.path().join("layout-host").exists());
        assert_eq!(sync_local(dir.path())?["synced"], false);
        Ok(())
    }

    #[test]
    fn sync_failure_cannot_roll_back_local_stop_and_repeated_observation_is_quiet() -> Result<()> {
        let root = tempfile::tempdir()?;
        login(root.path())?;
        std::fs::write(root.path().join("layout-host"), b"blocked fixture")?;
        let mut db = Store::open(&root.path().join("agent-resources.sqlite3"), "test")?;
        let p = probe(1_800_000_000, 30.);
        assert!(record(root.path(), &mut db, &[p.clone()], p.checked_at).is_err());
        std::fs::remove_file(root.path().join("layout-host"))?;
        assert_eq!(
            held(
                &active_stops(root.path(), db.connection(), p.checked_at)?,
                &p,
                p.checked_at,
                60,
                70
            )
            .unwrap()
            .0,
            "quota_hard_stop"
        );
        record(root.path(), &mut db, &[p.clone()], p.checked_at)?;
        let before = texo_layout::control_plane::pending(root.path(), 256)?.len();
        record(root.path(), &mut db, &[p.clone()], p.checked_at + 1)?;
        assert_eq!(
            texo_layout::control_plane::pending(root.path(), 256)?.len(),
            before
        );
        Ok(())
    }

    #[test]
    fn known_stop_survives_partial_unknown_and_low_non_claude_window_syncs() -> Result<()> {
        let root = tempfile::tempdir()?;
        login(root.path())?;
        let mut db = Store::open(&root.path().join("agent-resources.sqlite3"), "test")?;
        let time = 1_800_000_000;
        let mut p = probe(time, 30.);
        p.quota.as_mut().unwrap().windows[1].remaining = f64::NAN;
        record(root.path(), &mut db, &[p.clone()], time)?;
        assert_eq!(
            held(
                &active_stops(root.path(), db.connection(), time)?,
                &p,
                time,
                60,
                70
            )
            .unwrap()
            .0,
            "quota_hard_stop"
        );
        p.agent = "codex".into();
        p.quota = Some(Quota {
            account: "c".repeat(64),
            windows: vec![Window {
                id: "codex/primary".into(),
                remaining: 19.,
                resets_at: time + 200,
                duration_minutes: Some(60),
                label: None,
            }],
        });
        record(root.path(), &mut db, &[p.clone()], time)?;
        assert_eq!(
            texo_layout::control_plane::get(root.path(), "quota_stop", pool(&p).unwrap())?["remaining"],
            19.
        );
        std::fs::write(root.path().join("sync-account.json"), b"corrupt")?;
        assert!(active_stops(root.path(), db.connection(), time).is_err());
        Ok(())
    }
    #[test]
    fn stricter_gate_stop_is_global_without_falsifying_observed_remaining() -> Result<()> {
        let a = tempfile::tempdir()?;
        let b = tempfile::tempdir()?;
        login(a.path())?;
        login(b.path())?;
        let da = Store::open(&a.path().join("agent-resources.sqlite3"), "a")?;
        let db = Store::open(&b.path().join("agent-resources.sqlite3"), "b")?;
        let time = 1_800_000_000;
        let p = probe(time, 50.);
        record_gate_stops(a.path(), da.connection(), &[p.clone()], time, 50, 70)?;
        assert_eq!(
            texo_layout::control_plane::get(a.path(), "quota_stop", pool(&p).unwrap())?["remaining"],
            50.
        );
        transfer(a.path(), b.path())?;
        let optimistic = probe(time, 90.);
        assert_eq!(
            held(
                &active_stops(b.path(), db.connection(), time)?,
                &optimistic,
                time,
                60,
                70
            ),
            Some(("quota_paused", time + 100))
        );
        Ok(())
    }
    #[test]
    fn configured_provider_stop_and_entitlements_are_conservative() -> Result<()> {
        let root = tempfile::tempdir()?;
        login(root.path())?;
        let db = Store::open(&root.path().join("resources.sqlite3"), "test")?;
        let time = 1_800_000_000;
        let mut p = probe(time, 45.);
        p.agent = "antigravity".into();
        let account = p.quota.as_ref().unwrap().account.clone();
        p.pool_evidence = Some(PoolEvidence {
            account_digest: account.clone(),
            entitlement_digest: "e".repeat(64),
            source: "fixture".into(),
        });
        let observed = record_minimum(db.connection(), &[p.clone()], time, 50.)?;
        sync_observations(root.path(), &observed, time)?;
        p.quota.as_mut().unwrap().windows[0].remaining = 99.;
        let stops = active_stops(root.path(), db.connection(), time)?;
        assert_eq!(held(&stops, &p, time, 60, 70).unwrap().0, "quota_paused");
        p.pool_evidence.as_mut().unwrap().entitlement_digest = "f".repeat(64);
        assert!(held(&stops, &p, time, 60, 70).is_none());
        p.pool_evidence = None;
        assert!(held(&stops, &p, time, 60, 70).is_none());
        Ok(())
    }
}
