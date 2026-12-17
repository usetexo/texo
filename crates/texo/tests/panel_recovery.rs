#![cfg(target_os = "macos")]

use serde_json::{Value, json};
use std::fs;
use std::os::unix::{fs::MetadataExt, process::CommandExt};
use std::process::{Child, Command};

struct Recovery {
    home: tempfile::TempDir,
    session: std::path::PathBuf,
    device: u64,
    inode: u64,
}

impl Recovery {
    fn new() -> Self {
        let home = tempfile::tempdir().unwrap();
        let session = home.path().join("agents/reboot");
        fs::create_dir_all(&session).unwrap();
        let lock = fs::File::create(session.join("runtime.lock")).unwrap();
        let metadata = lock.metadata().unwrap();
        Self {
            home,
            session,
            device: metadata.dev(),
            inode: metadata.ino(),
        }
    }

    fn retire(&self, record: &Value) -> std::process::Output {
        let records = self.session.join("host-processes.json");
        let data = json!([record]);
        fs::write(&records, serde_json::to_vec(&data).unwrap()).unwrap();
        let output = Command::new(env!("CARGO_BIN_EXE_texo"))
            .args(["__session-host", "--retire-panel", "reboot"])
            .env("TEXO_HOME", self.home.path())
            .output()
            .unwrap();
        let result: Value = serde_json::from_slice(&fs::read(records).unwrap()).unwrap();
        assert_eq!(
            result,
            if output.status.success() {
                json!([])
            } else {
                data
            }
        );
        output
    }
}

struct LiveGroup(Child);

impl LiveGroup {
    fn spawn() -> Self {
        Self(
            Command::new("/bin/sleep")
                .arg("30")
                .process_group(0)
                .spawn()
                .unwrap(),
        )
    }
}

impl Drop for LiveGroup {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

fn assert_ownership_rejected(output: std::process::Output) {
    assert!(!output.status.success());
    assert!(
        String::from_utf8_lossy(&output.stderr)
            .contains("upstream ownership belongs to another data resource")
    );
}

#[test]
fn legacy_preboot_receipt_recovers_after_device_number_changes() {
    let recovery = Recovery::new();
    let output = recovery.retire(&json!({
        "pid": i32::MAX,
        "start": "1:0",
        "resource": format!("{}:{}", recovery.device + 1, recovery.inode),
    }));
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn previous_boot_receipt_never_signals_a_reused_process_group() {
    let recovery = Recovery::new();
    let mut live = LiveGroup::spawn();
    let output = recovery.retire(&json!({
        "pid": live.0.id(),
        "start": "1:0",
        "boot_id": "ffffffff-ffff-ffff-ffff-ffffffffffff",
        "resource": format!("{}:{}", recovery.device + 1, recovery.inode),
    }));
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(live.0.try_wait().unwrap().is_none());
}

#[test]
fn copied_or_ambiguous_receipts_cannot_clear_ownership() {
    let recovery = Recovery::new();
    let mut live = LiveGroup::spawn();
    let boot = Command::new("/usr/sbin/sysctl")
        .args(["-n", "kern.bootsessionuuid"])
        .output()
        .unwrap();
    assert!(
        boot.status.success(),
        "{}",
        String::from_utf8_lossy(&boot.stderr)
    );
    let boot = String::from_utf8(boot.stdout).unwrap();
    let device_changed = format!("{}:{}", recovery.device + 1, recovery.inode);

    assert_ownership_rejected(recovery.retire(&json!({
        "pid": live.0.id(),
        "start": "1:0",
        "resource": device_changed,
    })));
    assert_ownership_rejected(recovery.retire(&json!({
        "pid": i32::MAX,
        "start": format!("{}:0", std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs()),
        "resource": device_changed,
    })));
    assert_ownership_rejected(recovery.retire(&json!({
        "pid": i32::MAX,
        "start": "1:0",
        "boot_id": boot.trim(),
        "resource": device_changed,
    })));
    assert_ownership_rejected(recovery.retire(&json!({
        "pid": i32::MAX,
        "start": "1:0",
        "boot_id": "ffffffff-ffff-ffff-ffff-ffffffffffff",
        "resource": format!("{}:{}", recovery.device, recovery.inode + 1),
    })));
    assert!(live.0.try_wait().unwrap().is_none());
}
