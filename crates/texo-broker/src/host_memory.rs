//! A broker-wide gate for process starts on the machine doing the work.
use std::sync::Mutex;
use std::time::Duration;
use tokio::sync::broadcast;
use texo_proto::broker::Event;
use tokio::time::Instant;

const PROBE_INTERVAL: Duration = Duration::from_secs(5);
const RECOVERY: Duration = Duration::from_secs(15);
const DEFAULT_MIN_FREE_PERCENT: u64 = 10;
const MAX_MIN_FREE_PERCENT: u64 = 95;
const MIN_FREE_PERCENT_ENV: &str = "TEXO_HOST_MEMORY_MIN_FREE_PERCENT";

#[cfg(all(any(target_os = "macos", target_os = "linux"), not(test)))]
fn min_free_percent() -> u64 {
    parse_min_free_percent(std::env::var(MIN_FREE_PERCENT_ENV).ok().as_deref())
}

fn parse_min_free_percent(raw: Option<&str>) -> u64 {
    let Some(raw) = raw.map(str::trim).filter(|value| !value.is_empty()) else {
        return DEFAULT_MIN_FREE_PERCENT;
    };
    match raw.parse::<u64>() {
        Ok(value) => value.min(MAX_MIN_FREE_PERCENT),
        Err(_) => {
            tracing::warn!(
                env = MIN_FREE_PERCENT_ENV,
                value = raw,
                default = DEFAULT_MIN_FREE_PERCENT,
                "invalid host memory percentage threshold; falling back to default"
            );
            DEFAULT_MIN_FREE_PERCENT
        }
    }
}

#[derive(Clone, Debug, thiserror::Error)]
pub(super) enum Denied {
    #[error("HOST_MEMORY_LOW: Startup deferred due to high memory pressure on the execution machine: {0}")]
    Pressure(String),
    #[error("HOST_MEMORY_UNKNOWN: Startup deferred because memory status is temporarily unavailable")]
    Unknown,
}

#[derive(Default)]
pub(super) struct Gate {
    hold: Mutex<Option<Hold>>,
}

struct Hold {
    reason: Denied,
    healthy_since: Option<Instant>,
}

impl Gate {
    pub(super) fn admit(&self) -> Result<(), Denied> {
        match self.hold.lock().unwrap().as_ref() {
            Some(hold) => Err(hold.reason.clone()),
            None => Ok(()),
        }
    }

    pub(super) fn sample(&self, events: &broadcast::Sender<Event>) {
        #[cfg(not(test))]
        let result = probe();
        #[cfg(test)]
        let result = Ok(());
        self.update(Instant::now(), result, events);
    }

    pub(super) async fn monitor(&self, events: &broadcast::Sender<Event>) {
        loop {
            tokio::time::sleep(PROBE_INTERVAL).await;
            self.sample(events);
        }
    }

    pub(super) fn update(&self, now: Instant, sample: Result<(), Denied>, events: &broadcast::Sender<Event>) {
        let mut hold = self.hold.lock().unwrap();
        let event = match sample {
            Err(reason) => {
                let was_blocked = hold.is_some();
                *hold = Some(Hold { reason: reason.clone(), healthy_since: None });
                if was_blocked {
                    return;
                }
                tracing::warn!(%reason, "pausing new session hosts");
                Event::HostMemoryChanged { blocked: true, reason: Some(reason.to_string()) }
            }
            Ok(()) => {
                let Some(blocked) = hold.as_mut() else { return };
                let since = *blocked.healthy_since.get_or_insert(now);
                if now.duration_since(since) < RECOVERY {
                    return;
                }
                *hold = None;
                tracing::info!("memory pressure recovered; resuming session host starts");
                Event::HostMemoryChanged { blocked: false, reason: None }
            }
        };
        let _ = events.send(event);
    }
}

#[cfg(any(target_os = "macos", test))]
fn check_macos_free_percent(level: i32, min_free_percent: u64) -> Result<(), Denied> {
    if !(0..=100).contains(&level) {
        return Err(Denied::Unknown);
    }
    let free_percent = level as u64;
    if min_free_percent > 0 && free_percent < min_free_percent {
        return Err(Denied::Pressure(format!(
            "macOS 可用内存 {free_percent}%，启动前需要至少 {min_free_percent}%"
        )));
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn read_macos_free_percent() -> Result<i32, Denied> {
    let mut level: libc::c_int = -1;
    let mut len = std::mem::size_of_val(&level);
    // XNU exports the system-wide free memory percentage (0..=100), matching `memory_pressure -Q`.
    // The kernel writes at most len bytes into the initialized integer.
    let result = unsafe {
        libc::sysctlbyname(
            c"kern.memorystatus_level".as_ptr(),
            (&mut level as *mut libc::c_int).cast(),
            &mut len,
            std::ptr::null_mut(),
            0,
        )
    };
    if result != 0 || len != std::mem::size_of_val(&level) {
        return Err(Denied::Unknown);
    }
    Ok(level)
}

#[cfg(all(target_os = "macos", not(test)))]
fn probe() -> Result<(), Denied> {
    check_macos_free_percent(read_macos_free_percent()?, min_free_percent())
}

#[cfg(all(target_os = "linux", not(test)))]
fn probe() -> Result<(), Denied> {
    linux::probe(min_free_percent())
}

#[cfg(all(not(any(target_os = "macos", target_os = "linux")), not(test)))]
fn probe() -> Result<(), Denied> {
    Ok(())
}

#[cfg(any(target_os = "linux", test))]
mod linux {
    use super::Denied;
    use std::path::{Component, Path, PathBuf};

    const MIB: u64 = 1024 * 1024;

    #[cfg(all(target_os = "linux", not(test)))]
    pub(super) fn probe(min_free_percent: u64) -> Result<(), Denied> {
        let meminfo = read(Path::new("/proc/meminfo"))?;
        let groups = read(Path::new("/proc/self/cgroup"))?;
        let mounts = read(Path::new("/proc/self/mountinfo"))?;
        check(&meminfo, &groups, &mounts, min_free_percent)
    }

    fn read(path: &Path) -> Result<String, Denied> {
        std::fs::read_to_string(path).map_err(|_| Denied::Unknown)
    }

    pub(super) fn check(
        meminfo: &str,
        groups: &str,
        mounts: &str,
        min_free_percent: u64,
    ) -> Result<(), Denied> {
        let field = |key| {
            meminfo
                .lines()
                .find_map(|line| {
                    line.strip_prefix(key)?
                        .split_whitespace()
                        .next()?
                        .parse::<u64>()
                        .ok()?
                        .checked_mul(1024)
                })
                .ok_or(Denied::Unknown)
        };
        check_available(
            "Linux 主机",
            field("MemAvailable:")?,
            field("MemTotal:")?,
            min_free_percent,
        )?;
        if let Some((mount, group)) = cgroup_path(groups, mounts) {
            for path in group.ancestors() {
                if !path.starts_with(&mount) {
                    break;
                }
                let limit = match std::fs::read_to_string(path.join("memory.max")) {
                    Ok(limit) => limit,
                    Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
                    Err(_) => return Err(Denied::Unknown),
                };
                if limit.trim() == "max" {
                    continue;
                }
                let limit: u64 = limit.trim().parse().map_err(|_| Denied::Unknown)?;
                let current: u64 = read(&path.join("memory.current"))?
                    .trim()
                    .parse()
                    .map_err(|_| Denied::Unknown)?;
                let reclaimable = std::fs::read_to_string(path.join("memory.stat"))
                    .ok()
                    .and_then(|stat| {
                        stat.lines().find_map(|line| {
                            line.strip_prefix("inactive_file ")?.parse::<u64>().ok()
                        })
                    })
                    .unwrap_or(0);
                check_available(
                    "Linux cgroup",
                    limit.saturating_sub(current.saturating_sub(reclaimable)),
                    limit,
                    min_free_percent,
                )?;
            }
        }
        Ok(())
    }

    fn check_available(
        scope: &str,
        available: u64,
        total: u64,
        min_free_percent: u64,
    ) -> Result<(), Denied> {
        if total == 0 {
            return Err(Denied::Unknown);
        }
        if min_free_percent == 0 {
            return Ok(());
        }
        let clamped_available = available.min(total);
        if u128::from(clamped_available) * 100 < u128::from(total) * u128::from(min_free_percent) {
            let percent = (u128::from(clamped_available) * 100 / u128::from(total)) as u64;
            return Err(Denied::Pressure(format!(
                "{scope} 可用内存 {percent}%（{} / {} MiB），启动前需要至少 {min_free_percent}%",
                clamped_available / MIB,
                total / MIB
            )));
        }
        Ok(())
    }

    fn cgroup_path(groups: &str, mounts: &str) -> Option<(PathBuf, PathBuf)> {
        let group = Path::new(groups.lines().find_map(|line| line.strip_prefix("0::"))?);
        let safe = group.is_absolute()
            && group
                .components()
                .all(|part| matches!(part, Component::RootDir | Component::Normal(_)));
        mounts
            .lines()
            .filter_map(|line| {
                let (fields, fs) = line.split_once(" - ")?;
                if fs.split_whitespace().next()? != "cgroup2" {
                    return None;
                }
                let mut fields = fields.split_whitespace().skip(3);
                let root = mount_path(fields.next()?);
                let mount = mount_path(fields.next()?);
                let relative = if safe {
                    group.strip_prefix(&root).ok()
                } else {
                    None
                };
                if let Some(relative) = relative {
                    let path = mount.join(relative);
                    return Some((root.components().count(), mount, path));
                }
                // A cgroup namespace can expose the container's own group as "/".
                (group == Path::new("/") || !safe).then(|| (0, mount.clone(), mount))
            })
            .max_by_key(|(depth, _, _)| *depth)
            .map(|(_, mount, path)| (mount, path))
    }

    fn mount_path(field: &str) -> PathBuf {
        field
            .replace("\\040", " ")
            .replace("\\011", "\t")
            .replace("\\012", "\n")
            .replace("\\134", "\\")
            .into()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn admission_uses_the_last_sample_and_recovers_after_stable_memory() {
        let gate = Gate::default();
        let (events, mut rx) = broadcast::channel(8);
        let start = Instant::now();
        let sample = |seconds, result| gate.update(start + Duration::from_secs(seconds), result, &events);
        sample(0, Ok(()));
        gate.admit().unwrap();
        gate.admit().unwrap();
        sample(5, Err(Denied::Unknown));
        assert!(matches!(rx.try_recv(), Ok(Event::HostMemoryChanged { blocked: true, .. })));
        sample(10, Ok(()));
        sample(15, Err(Denied::Unknown));
        sample(20, Ok(()));
        sample(30, Ok(()));
        assert!(gate.admit().is_err());
        assert!(rx.try_recv().is_err());
        sample(35, Ok(()));
        gate.admit().unwrap();
        assert!(matches!(rx.try_recv(), Ok(Event::HostMemoryChanged { blocked: false, .. })));
        sample(40, Ok(()));
        assert!(rx.try_recv().is_err());
    }

    #[test]
    fn min_free_percent_env_parsing_uses_default_and_clamps_bounds() {
        assert_eq!(parse_min_free_percent(None), DEFAULT_MIN_FREE_PERCENT);
        assert_eq!(parse_min_free_percent(Some("")), DEFAULT_MIN_FREE_PERCENT);
        assert_eq!(parse_min_free_percent(Some("  ")), DEFAULT_MIN_FREE_PERCENT);
        assert_eq!(parse_min_free_percent(Some("abc")), DEFAULT_MIN_FREE_PERCENT);
        assert_eq!(parse_min_free_percent(Some("-5")), DEFAULT_MIN_FREE_PERCENT);
        assert_eq!(parse_min_free_percent(Some("0")), 0);
        assert_eq!(parse_min_free_percent(Some("15")), 15);
        assert_eq!(parse_min_free_percent(Some("100")), MAX_MIN_FREE_PERCENT);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_sysctl_reads_free_memory_percentage() {
        let level = read_macos_free_percent().expect("kern.memorystatus_level should be readable");
        assert!((0..=100).contains(&level), "unexpected memorystatus_level: {level}");
    }

    #[test]
    fn macos_threshold_checks_free_percentage_and_rejects_invalid_levels() {
        assert!(check_macos_free_percent(10, 10).is_ok());
        assert!(check_macos_free_percent(48, 10).is_ok());
        assert!(matches!(
            check_macos_free_percent(9, 10),
            Err(Denied::Pressure(ref message)) if message.contains("9%") && message.contains("10%")
        ));
        assert!(check_macos_free_percent(0, 0).is_ok());
        assert!(matches!(check_macos_free_percent(-1, 10), Err(Denied::Unknown)));
        assert!(matches!(check_macos_free_percent(101, 10), Err(Denied::Unknown)));
    }

    #[test]
    fn linux_checks_inherited_limits_and_accounts_for_inactive_file_cache() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::create_dir_all(dir.path().join("worker/child")).unwrap();
        let worker = dir.path().join("worker");
        let mib = 1024 * 1024;
        std::fs::write(worker.join("memory.max"), (1024 * mib).to_string()).unwrap();
        std::fs::write(worker.join("memory.current"), (950 * mib).to_string()).unwrap();
        let meminfo = "MemTotal: 16777216 kB\nMemAvailable: 8388608 kB";
        let group = "0::/service/worker/child";
        let mounts = format!(
            "20 13 0:6 /service {} rw - cgroup2 cgroup rw",
            dir.path().display()
        );
        assert!(matches!(
            linux::check(meminfo, group, &mounts, 10),
            Err(Denied::Pressure(ref message)) if message.contains("7%") && message.contains("10%")
        ));
        std::fs::write(
            worker.join("memory.stat"),
            format!("inactive_file {}\n", 400 * mib),
        )
        .unwrap();
        assert!(linux::check(meminfo, group, &mounts, 10).is_ok());
        assert!(matches!(
            linux::check(meminfo, group, &mounts, 50),
            Err(Denied::Pressure(ref message)) if message.contains("46%") && message.contains("50%")
        ));
        assert!(matches!(
            linux::check(
                "MemTotal: 16777216 kB\nMemAvailable: 100 kB",
                group,
                &mounts,
                10
            ),
            Err(Denied::Pressure(ref message)) if message.contains("0%") && message.contains("10%")
        ));
        assert!(linux::check(
            "MemTotal: 16777216 kB\nMemAvailable: 100 kB",
            group,
            &mounts,
            0
        )
        .is_ok());
    }
}
