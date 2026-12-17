//! Execution-host power state. Only model requests reconnect; tools never replay.
use std::sync::OnceLock;
use tokio::sync::watch;

#[derive(Clone, Copy, Debug, Default)]
pub struct State {
    pub sleeping: bool,
    pub epoch: u64,
}
fn channel() -> &'static watch::Sender<State> {
    static CHANNEL: OnceLock<watch::Sender<State>> = OnceLock::new();
    CHANNEL.get_or_init(|| watch::channel(State::default()).0)
}
pub fn subscribe() -> watch::Receiver<State> {
    channel().subscribe()
}
pub fn epoch() -> u64 {
    channel().borrow().epoch
}
pub fn notify(sleeping: bool, detected_resume: bool) -> bool {
    let mut changed = false;
    channel().send_if_modified(|state| {
        if state.sleeping == sleeping && !detected_resume {
            return false;
        }
        state.sleeping = sleeping;
        if !sleeping {
            state.epoch = state.epoch.saturating_add(1);
        }
        changed = true;
        true
    });
    changed
}

#[derive(Debug)]
pub struct Suspension {
    pub sleep_at_ms: u64,
    pub wake_at_ms: u64,
}
pub struct Monitor {
    last: Option<(u64, u64)>,
}
impl Default for Monitor {
    fn default() -> Self {
        Self {
            last: kernel_times(),
        }
    }
}
impl Monitor {
    pub fn poll(&mut self) -> Option<Suspension> {
        let next = kernel_times()?;
        let previous = self.last.replace(next)?;
        #[cfg(target_os = "macos")]
        {
            if next.1 > previous.1 && next.1 >= next.0 {
                return Some(Suspension {
                    sleep_at_ms: next.0,
                    wake_at_ms: next.1,
                });
            }
        }
        #[cfg(target_os = "linux")]
        {
            let slept = next
                .0
                .saturating_sub(previous.0)
                .saturating_sub(next.1.saturating_sub(previous.1));
            if slept >= 1000 {
                let wake = crate::trace::now_ms() as u64;
                return Some(Suspension {
                    sleep_at_ms: wake.saturating_sub(slept),
                    wake_at_ms: wake,
                });
            }
        }
        None
    }
}
#[cfg(target_os = "macos")]
fn kernel_times() -> Option<(u64, u64)> {
    fn read(name: &std::ffi::CStr) -> Option<u64> {
        let mut value: libc::timeval = unsafe { std::mem::zeroed() };
        let mut size = std::mem::size_of_val(&value);
        let result = unsafe {
            libc::sysctlbyname(
                name.as_ptr(),
                (&mut value as *mut libc::timeval).cast(),
                &mut size,
                std::ptr::null_mut(),
                0,
            )
        };
        (result == 0
            && size == std::mem::size_of_val(&value)
            && value.tv_sec >= 0
            && value.tv_usec >= 0)
            .then_some((value.tv_sec as u64) * 1000 + (value.tv_usec as u64) / 1000)
    }
    Some((read(c"kern.sleeptime")?, read(c"kern.waketime")?))
}
#[cfg(target_os = "linux")]
fn kernel_times() -> Option<(u64, u64)> {
    fn read(clock: libc::clockid_t) -> Option<u64> {
        let mut value: libc::timespec = unsafe { std::mem::zeroed() };
        let result = unsafe { libc::clock_gettime(clock, &mut value) };
        (result == 0).then_some((value.tv_sec as u64) * 1000 + (value.tv_nsec as u64) / 1_000_000)
    }
    Some((read(libc::CLOCK_BOOTTIME)?, read(libc::CLOCK_MONOTONIC)?))
}
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn kernel_times() -> Option<(u64, u64)> {
    None
}
