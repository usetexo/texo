#[cfg(unix)]
use serde::{Deserialize, Serialize};
#[cfg(unix)]
use serde_json::Value;

#[cfg(unix)]
pub mod schedule {
    use super::*;

    /// Provider snapshots are optional unless a threshold is selected. Unknown/stale is never 100%.
    fn quota_reason(minimum: u8, observation: &Value, now_s: u64) -> Option<&'static str> {
        let quota = &observation["quota"];
        if observation["agent"] == "claude" {
            if let Some(reason) = crate::teams::claude_quota_reason(quota, now_s) {
                return Some(reason);
            }
        }
        if minimum == 0 {
            return None;
        }
        let checked = quota_checked(quota)?;
        if checked > now_s || now_s - checked > 300 {
            return Some("Quota record is stale");
        }
        let Some(windows) = quota["windows"].as_array().filter(|w| !w.is_empty()) else {
            return Some("Missing quota window");
        };
        for window in windows {
            let Some(used) = window["utilization"]
                .as_f64()
                .filter(|v| v.is_finite() && (0.0..=1.0).contains(v))
            else {
                return Some("Quota is unknown");
            };
            if crate::teams::quota_reset_seconds(&window["resets_at"]).is_none_or(|r| r <= now_s) {
                return Some("Quota reset time is unknown");
            }
            if (1.0 - used) * 100.0 <= f64::from(minimum) {
                return Some("Quota stop threshold reached");
            }
        }
        None
    }
    fn quota_checked(quota: &Value) -> Option<u64> {
        quota["checked_at"].as_u64().or_else(|| {
            if quota.get("checked_at").is_none() {
                quota["timestamp_ms"].as_u64().map(|ms| ms / 1000)
            } else {
                None
            }
        })
    }
    pub fn quota_stop(minimum: u8, observation: &Value, now_s: u64) -> Option<&'static str> {
        if minimum > 0 && quota_checked(&observation["quota"]).is_none() {
            return Some("Quota is unknown; check account quota");
        }
        quota_reason(minimum, observation, now_s)
    }
    #[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
    #[serde(tag = "kind", rename_all = "snake_case")]
    pub enum Spec {
        Every { seconds: u64 },
        Daily { hour: u32, minute: u32 },
        Once { at_ms: u64 },
    }

    impl Spec {
        ///
        pub fn next_after(&self, from_ms: u64) -> u64 {
            match self {
                Self::Every { seconds } => from_ms.saturating_add(seconds.saturating_mul(1000)),
                Self::Daily { hour, minute } => next_daily_after(*hour, *minute, from_ms),
                Self::Once { at_ms } => {
                    if *at_ms > from_ms {
                        *at_ms
                    } else {
                        0
                    }
                }
            }
        }

        pub fn describe(&self) -> String {
            match self {
                Self::Every { seconds } => format!("Every {}", human_interval(*seconds)),
                Self::Daily { hour, minute } => format!("Daily at {hour:02}:{minute:02}"),
                Self::Once { at_ms } => format!("Once at {}", fmt_local(*at_ms)),
            }
        }
    }

    pub fn local_tm(ms: u64) -> libc::tm {
        #[allow(deprecated)]
        let seconds = (ms / 1000) as libc::time_t;
        let mut tm: libc::tm = unsafe { std::mem::zeroed() };
        unsafe {
            libc::localtime_r(&seconds, &mut tm);
        }
        tm
    }

    pub fn mktime_local(tm: &mut libc::tm) -> Option<u64> {
        tm.tm_isdst = -1;
        let seconds = unsafe { libc::mktime(tm) };
        (seconds >= 0).then_some(seconds as u64 * 1000)
    }

    ///
    pub fn next_daily_after(hour: u32, minute: u32, from_ms: u64) -> u64 {
        let mut tm = local_tm(from_ms);
        tm.tm_hour = hour as libc::c_int;
        tm.tm_min = minute as libc::c_int;
        tm.tm_sec = 0;
        if let Some(today) = mktime_local(&mut tm)
            && today > from_ms
        {
            return today;
        }
        tm.tm_mday += 1;
        tm.tm_hour = hour as libc::c_int;
        tm.tm_min = minute as libc::c_int;
        tm.tm_sec = 0;
        mktime_local(&mut tm).unwrap_or_else(|| from_ms.saturating_add(24 * 3600 * 1000))
    }

    pub fn fmt_local(ms: u64) -> String {
        if ms == 0 {
            return "—".into();
        }
        let tm = local_tm(ms);
        format!(
            "{:04}-{:02}-{:02} {:02}:{:02}",
            tm.tm_year + 1900,
            tm.tm_mon + 1,
            tm.tm_mday,
            tm.tm_hour,
            tm.tm_min
        )
    }

    fn human_interval(seconds: u64) -> String {
        if seconds % 86400 == 0 {
            format!("{} days", seconds / 86400)
        } else if seconds % 3600 == 0 {
            format!("{} hours", seconds / 3600)
        } else if seconds % 60 == 0 {
            format!("{} minutes", seconds / 60)
        } else {
            format!("{seconds} seconds")
        }
    }
}

#[cfg(feature = "schedule-store")]
pub mod storage {
    use anyhow::{Context, Result};
    use serde_json::{Value, json};
    use std::path::Path;
    pub fn database(path: &Path) -> Result<texo_storage::Store> {
        let mut db = texo_storage::Store::open(&texo_storage::database_path(path), "schedules")?;
        db.transaction(|tx| {
            if texo_storage::meta(tx, "imported")?.is_some() {
                return Ok(());
            }
            let mut root = match std::fs::read(path) {
                Ok(bytes) => serde_json::from_slice::<Value>(&bytes)
                    .context("invalid legacy schedules; original preserved")?,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => json!({"version":1}),
                Err(e) => return Err(e.into()),
            };
            let object = root.as_object_mut().context("invalid legacy schedules")?;
            anyhow::ensure!(
                object.get("version").and_then(Value::as_u64).unwrap_or(1) <= 1,
                "schedules are newer than this binary"
            );
            let mut keys = std::collections::BTreeSet::new();
            if let Some(tasks) = object.remove("tasks") {
                for (index, task) in tasks
                    .as_array()
                    .context("invalid legacy tasks")?
                    .iter()
                    .enumerate()
                {
                    let id = task
                        .get("id")
                        .and_then(Value::as_str)
                        .map(str::to_owned)
                        .unwrap_or_else(|| format!("#retained:{index}"));
                    anyhow::ensure!(keys.insert(id.clone()), "duplicate legacy task ID {id}");
                    texo_storage::put(tx, "tasks", &id, &serde_json::to_vec(task)?, index as i64)?;
                }
            }
            texo_storage::set_meta(tx, "legacy-root", &serde_json::to_vec(&root)?)?;
            texo_storage::set_meta(tx, "imported", b"1")
        })?;
        Ok(db)
    }
}
