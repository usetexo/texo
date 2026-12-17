//! One atomic settings document: preferences, monotonic generation and operation receipts.
//! Native AppSettingsStore uses the same lock/file contract (see SettingsTransactions.swift).
use anyhow::{Context, Result, bail};
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs::{self, File, OpenOptions},
    io::Write,
    os::fd::AsRawFd,
    path::Path,
};
const META: &str = "_ctxSettingsTransactions";
const PROTOCOL: &str = "ctx.settings/1";
const MAX_BYTES: u64 = 16 * 1024 * 1024;
struct Lock(File);
impl Drop for Lock {
    fn drop(&mut self) {
        unsafe {
            libc::flock(self.0.as_raw_fd(), libc::LOCK_UN);
        }
    }
}
fn lock(path: &Path) -> Result<Lock> {
    fs::create_dir_all(path.parent().context("settings parent")?)?;
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .open(path.with_extension("lock"))?;
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } != 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok(Lock(file))
}
fn load(path: &Path) -> Result<Value> {
    match fs::read(path) {
        Ok(b) => {
            if b.len() as u64 > MAX_BYTES {
                bail!("settings too large")
            };
            let value: Value = serde_json::from_slice(&b)?;
            if !value.is_object() {
                bail!("settings object required")
            };
            Ok(value)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(json!({})),
        Err(e) => Err(e.into()),
    }
}
fn metadata(root: &Value) -> Result<Option<Value>> {
    let Some(m) = root.get(META) else {
        return Ok(None);
    };
    if m["version"] != 1
        || !m["resource"]
            .as_str()
            .is_some_and(|s| s.len() == 32 && s.bytes().all(|c| c.is_ascii_hexdigit()))
        || !m["generation"]
            .as_u64()
            .is_some_and(|v| v <= 9_007_199_254_740_991)
        || !m["receipts"].is_object()
    {
        bail!("settings receipt metadata damaged")
    }
    for (id, r) in m["receipts"].as_object().unwrap() {
        if r["requestID"] != id.as_str()
            || r["resource"] != m["resource"]
            || !r["commandHash"]
                .as_str()
                .is_some_and(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
            || !r["base"]
                .as_u64()
                .zip(r["generation"].as_u64())
                .is_some_and(|(base, g)| {
                    g > 0
                        && g <= m["generation"].as_u64().unwrap()
                        && base <= 9_007_199_254_740_991
                        && ((r["outcome"] == "applied" && base.checked_add(1) == Some(g))
                            || (r["outcome"] == "conflict" && base.checked_add(1) != Some(g))
                            || r["outcome"] == "fenced")
                })
            || !matches!(
                r["outcome"].as_str(),
                Some("applied" | "conflict" | "fenced")
            )
        {
            bail!("settings receipt damaged")
        }
    }
    Ok(Some(m.clone()))
}
fn ensure(root: &mut Value) -> Result<()> {
    if metadata(root)?.is_none() {
        root[META] = json!({"version":1,"resource":format!("{:032x}",rand::random::<u128>()),"generation":0,"receipts":{}});
    }
    Ok(())
}
fn store(path: &Path, root: &Value) -> Result<()> {
    let bytes = serde_json::to_vec(root)?;
    if bytes.len() as u64 > MAX_BYTES {
        bail!("settings receipt capacity reached")
    }
    let temp = path.with_extension(format!(
        "{}.{}.tmp",
        std::process::id(),
        rand::random::<u64>()
    ));
    let result = (|| -> Result<()> {
        use std::os::unix::fs::OpenOptionsExt;
        let mut f = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&temp)?;
        f.write_all(&bytes)?;
        f.sync_all()?;
        fs::rename(&temp, path)?;
        File::open(path.parent().unwrap())?.sync_all()?;
        Ok(())
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temp);
    }
    result
}
fn snapshot(root: &Value, receipt: Value) -> Value {
    let mut settings = root.as_object().unwrap().clone();
    settings.remove(META);
    json!({"protocol":PROTOCOL,"capabilities":{"fence":"ctx.settings.fence/1"},"authority":{"resource":root[META]["resource"],"generation":root[META]["generation"]},"settings":settings,"receipt":receipt})
}
pub fn read(path: &Path) -> Result<Value> {
    let _guard = lock(path)?;
    let mut root = load(path)?;
    metadata(&root)?;
    root.as_object_mut().unwrap().remove(META);
    Ok(root)
}
pub fn legacy_patch(path: &Path, patch: &Map<String, Value>) -> Result<Value> {
    let _guard = lock(path)?;
    let mut root = load(path)?;
    ensure(&mut root)?;
    for (k, v) in patch {
        if k == META {
            bail!("reserved key")
        };
        root[k] = v.clone();
    }
    if root[META]["generation"].as_u64().unwrap() >= 9_007_199_254_740_991 {
        bail!("generation exhausted")
    }
    root[META]["generation"] = json!(
        root[META]["generation"]
            .as_u64()
            .unwrap()
            .checked_add(1)
            .context("generation exhausted")?
    );
    store(path, &root)?;
    Ok(snapshot(&root, Value::Null)["settings"].clone())
}
pub fn command_hash(resource: &str, generation: u64, command: &str) -> String {
    format!(
        "{:x}",
        Sha256::digest(format!("{resource}\n{generation}\n{command}").as_bytes())
    )
}
fn intent(c: &Value) -> Result<(&str, &str, u64, &str, &str, Map<String, Value>)> {
    let o = c.as_object().context("intent object")?;
    if o.len() != 5 {
        bail!("invalid intent fields")
    }
    let id = c["requestID"].as_str().context("requestID")?;
    let resource = c["resource"].as_str().context("resource")?;
    let generation = c["generation"].as_u64().context("generation")?;
    let text = c["commandJSON"].as_str().context("commandJSON")?;
    let hash = c["commandHash"].as_str().context("commandHash")?;
    if id.is_empty()
        || id.len() > 80
        || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        || generation > 9_007_199_254_740_991
        || resource.len() != 32
        || !resource.bytes().all(|b| b.is_ascii_hexdigit())
        || text.len() > 32768
        || hash != command_hash(resource, generation, text)
    {
        bail!("invalid settings identity")
    }
    let patch: Value = serde_json::from_str(text)?;
    let patch = patch.as_object().context("patch object")?.clone();
    if patch.is_empty() {
        bail!("empty patch")
    };
    super::settings_ops::validate(&patch)?;
    Ok((id, resource, generation, text, hash, patch))
}
pub fn transaction(path: &Path, c: &Value) -> Result<Value> {
    let action = c["action"].as_str().context("action")?;
    if action == "read" {
        if c.as_object().map(|o| o.len()) != Some(1) {
            bail!("unexpected read fields")
        }
        let _guard = lock(path)?;
        let mut root = load(path)?;
        let missing = metadata(&root)?.is_none();
        ensure(&mut root)?;
        if missing {
            store(path, &root)?
        };
        return Ok(snapshot(&root, Value::Null));
    }
    if !["execute", "query", "fence"].contains(&action) || c.as_object().map(|o| o.len()) != Some(2)
    {
        bail!("invalid settings action")
    }
    let (id, resource, generation, _text, hash, patch) = intent(&c["intent"])?;
    let _guard = lock(path)?;
    let mut root = load(path)?;
    // Query never initializes or repairs a missing/corrupt authority.
    if metadata(&root)?.is_none() {
        if action != "execute" {
            return Ok(json!({"protocol":PROTOCOL,"receipt":null}));
        }
        ensure(&mut root)?;
    }
    if root[META]["resource"] != resource {
        return Ok(snapshot(&root, Value::Null));
    }
    if let Some(receipt) = root[META]["receipts"].get(id) {
        if receipt["commandHash"] != hash || receipt["base"] != generation {
            bail!("requestID already bound to another command")
        }
        File::open(path)?.sync_all()?;
        File::open(path.parent().unwrap())?.sync_all()?;
        return Ok(snapshot(&root, receipt.clone()));
    }
    if action == "query" {
        return Ok(snapshot(&root, Value::Null));
    }
    if root[META]["receipts"].as_object().unwrap().len() >= 16384 {
        bail!("settings receipt capacity reached; no receipt was removed")
    }
    let current = root[META]["generation"].as_u64().unwrap();
    let outcome = if action == "fence" {
        "fenced"
    } else if generation == current {
        "applied"
    } else {
        "conflict"
    };
    if current >= 9_007_199_254_740_991 {
        bail!("generation exhausted")
    }
    let next = current + 1;
    if outcome == "applied" {
        for (k, v) in patch {
            root[k] = v;
        }
    }
    let receipt = json!({"requestID":id,"commandHash":hash,"resource":resource,"base":generation,"outcome":outcome,"generation":next});
    root[META]["generation"] = json!(next);
    root[META]["receipts"][id] = receipt.clone();
    store(path, &root)?;
    Ok(snapshot(&root, receipt))
}

#[cfg(test)]
mod tests {
    use super::*;
    fn setup() -> (tempfile::TempDir, std::path::PathBuf, Value) {
        let d = tempfile::tempdir().unwrap();
        let p = d.path().join("settings.json");
        let s = transaction(&p, &json!({"action":"read"})).unwrap();
        (d, p, s)
    }
    fn intent_for(s: &Value, id: &str, patch: Value) -> Value {
        let resource = s["authority"]["resource"].as_str().unwrap();
        let generation = s["authority"]["generation"].as_u64().unwrap();
        let text = patch.to_string();
        json!({"requestID":id,"resource":resource,"generation":generation,"commandJSON":text,"commandHash":command_hash(resource,generation,&text)})
    }
    fn call(p: &Path, action: &str, i: &Value) -> Value {
        transaction(p, &json!({"action":action,"intent":i})).unwrap()
    }
    #[test]
    fn durable_receipt_and_value_are_committed_together() {
        let (_d, p, s) = setup();
        let i = intent_for(&s, "a", json!({"homePage":"A"}));
        let r = call(&p, "execute", &i);
        assert_eq!(r["receipt"]["outcome"], "applied");
        assert_eq!(r["settings"]["homePage"], "A");
        assert_eq!(call(&p, "query", &i)["receipt"], r["receipt"]);
        assert_eq!(call(&p, "execute", &i), r);
        let changed = intent_for(&s, "a", json!({"homePage":"B"}));
        assert!(transaction(&p, &json!({"action":"execute","intent":changed})).is_err());
        assert_eq!(read(&p).unwrap()["homePage"], "A");
    }
    #[test]
    fn equal_snapshot_is_not_a_receipt_and_late_old_write_cannot_undo_opposite_write() {
        let (_d, p, _) = setup();
        legacy_patch(&p, json!({"homePage":"A"}).as_object().unwrap()).unwrap();
        let s = transaction(&p, &json!({"action":"read"})).unwrap();
        let old = intent_for(&s, "old", json!({"homePage":"A"}));
        assert!(call(&p, "query", &old)["receipt"].is_null());
        let opposite = intent_for(&s, "opposite", json!({"homePage":"B"}));
        assert_eq!(
            call(&p, "execute", &opposite)["receipt"]["outcome"],
            "applied"
        );
        let late = call(&p, "execute", &old);
        assert_eq!(late["receipt"]["outcome"], "conflict");
        assert_eq!(late["settings"]["homePage"], "B");
    }
    #[test]
    fn legacy_external_same_value_and_aba_both_advance_generation() {
        let (_d, p, s) = setup();
        let i = intent_for(&s, "a", json!({"homePage":"C"}));
        for value in ["A", "B", "A", "A"] {
            legacy_patch(&p, json!({"homePage":value}).as_object().unwrap()).unwrap();
        }
        let r = call(&p, "execute", &i);
        assert_eq!(r["receipt"]["outcome"], "conflict");
        assert_eq!(r["settings"]["homePage"], "A");
        assert_eq!(r["authority"]["generation"], 5);
    }
    #[test]
    fn concurrent_cores_cannot_both_commit_the_same_base() {
        let (_d, p, s) = setup();
        let a = intent_for(&s, "a", json!({"homePage":"A"}));
        let b = intent_for(&s, "b", json!({"webIdleMinutes":30}));
        let p2 = p.clone();
        let t = std::thread::spawn(move || call(&p2, "execute", &a));
        let r = call(&p, "execute", &b);
        let r2 = t.join().unwrap();
        let outcomes = [
            r["receipt"]["outcome"].as_str().unwrap(),
            r2["receipt"]["outcome"].as_str().unwrap(),
        ];
        assert!(outcomes.contains(&"applied") && outcomes.contains(&"conflict"));
    }
    #[test]
    fn corrupt_and_unwritable_authorities_never_reset_or_claim_success() {
        let (d, p, s) = setup();
        let i = intent_for(&s, "a", json!({"homePage":"A"}));
        fs::write(&p, b"").unwrap();
        assert!(transaction(&p, &json!({"action":"execute","intent":i})).is_err());
        assert_eq!(fs::read(&p).unwrap(), b"");
        fs::remove_file(&p).unwrap();
        fs::create_dir(&p).unwrap();
        assert!(transaction(&p, &json!({"action":"execute","intent":i})).is_err());
        assert!(p.is_dir());
        let blocked = d.path().join("blocked");
        fs::write(&blocked, b"keep").unwrap();
        assert!(transaction(&blocked.join("settings.json"), &json!({"action":"read"})).is_err());
        assert_eq!(fs::read(&blocked).unwrap(), b"keep");
    }
    #[test]
    fn replacing_root_does_not_adopt_old_receipt_or_old_base() {
        let (_d, p, s) = setup();
        let i = intent_for(&s, "a", json!({"homePage":"A"}));
        call(&p, "execute", &i);
        fs::remove_file(&p).unwrap();
        let fresh = transaction(&p, &json!({"action":"read"})).unwrap();
        assert_ne!(s["authority"], fresh["authority"]);
        assert!(call(&p, "query", &i)["receipt"].is_null());
        assert!(call(&p, "execute", &i)["receipt"].is_null());
        assert!(read(&p).unwrap().get("homePage").is_none());
    }
    #[test]
    fn future_base_conflict_remains_readable_and_generation_exhaustion_is_fail_closed() {
        let (_d, p, mut s) = setup();
        s["authority"]["generation"] = json!(50);
        let future = intent_for(&s, "future", json!({"homePage":"unsafe"}));
        assert_eq!(
            call(&p, "execute", &future)["receipt"]["outcome"],
            "conflict"
        );
        assert_eq!(call(&p, "query", &future)["receipt"]["base"], 50);
        assert!(read(&p).unwrap().get("homePage").is_none());
        let mut root = load(&p).unwrap();
        root[META]["generation"] = json!(9_007_199_254_740_991u64);
        store(&p, &root).unwrap();
        let before = fs::read(&p).unwrap();
        assert!(legacy_patch(&p, json!({"homePage":"unsafe"}).as_object().unwrap()).is_err());
        assert_eq!(fs::read(&p).unwrap(), before);
        s["authority"]["generation"] = json!(9_007_199_254_740_992u64);
        let invalid = intent_for(&s, "invalid", json!({"homePage":"unsafe"}));
        assert!(transaction(&p, &json!({"action":"execute","intent":invalid})).is_err());
        assert_eq!(fs::read(&p).unwrap(), before);
    }
    #[test]
    fn wrong_types_never_commit_and_malformed_metadata_is_not_reinitialized() {
        let (_d, p, s) = setup();
        let before = fs::read(&p).unwrap();
        for patch in [
            json!({"homePage":true}),
            json!({"webIdleMinutes":1.5}),
            json!({"syncSidebar":"true"}),
        ] {
            let invalid = intent_for(&s, "invalid", patch);
            assert!(transaction(&p, &json!({"action":"execute","intent":invalid})).is_err());
            assert_eq!(fs::read(&p).unwrap(), before);
        }
        let mut root = load(&p).unwrap();
        root[META]["version"] = json!(true);
        store(&p, &root).unwrap();
        let damaged = fs::read(&p).unwrap();
        assert!(transaction(&p, &json!({"action":"read"})).is_err());
        assert_eq!(fs::read(&p).unwrap(), damaged);
    }
    #[test]
    fn unknown_fields_and_native_metadata_survive_legacy_patch() {
        let (_d, p, _) = setup();
        let mut root = load(&p).unwrap();
        root["futureNativeKey"] = json!([1, 2]);
        store(&p, &root).unwrap();
        legacy_patch(&p, json!({"homePage":"A"}).as_object().unwrap()).unwrap();
        assert_eq!(read(&p).unwrap()["futureNativeKey"], json!([1, 2]));
        assert!(read(&p).unwrap().get(META).is_none());
    }
    #[test]
    fn fence_blocks_unadmitted_id_without_applying_fields_and_is_idempotent() {
        let (_d, p, s) = setup();
        let old = intent_for(&s, "held", json!({"homePage":"late"}));
        let fenced = call(&p, "fence", &old);
        assert_eq!(fenced["receipt"]["outcome"], "fenced");
        assert_eq!(fenced["authority"]["generation"], 1);
        assert!(fenced["settings"].get("homePage").is_none());
        let before = fs::read(&p).unwrap();
        assert_eq!(call(&p, "fence", &old), fenced);
        assert_eq!(fs::read(&p).unwrap(), before);
        let new = intent_for(&fenced, "new", json!({"homePage":"opposite"}));
        call(&p, "execute", &new);
        let late = call(&p, "execute", &old);
        assert_eq!(late["receipt"], fenced["receipt"]);
        assert_eq!(late["settings"]["homePage"], "opposite");
    }
    #[test]
    fn fence_never_relabels_existing_applied_or_conflict_receipts() {
        let (_d, p, s) = setup();
        let applied = intent_for(&s, "applied", json!({"homePage":"saved"}));
        let a = call(&p, "execute", &applied);
        let stale = intent_for(&s, "stale", json!({"homePage":"wrong"}));
        let c = call(&p, "execute", &stale);
        let bytes = fs::read(&p).unwrap();
        assert_eq!(call(&p, "fence", &applied)["receipt"], a["receipt"]);
        assert_eq!(call(&p, "fence", &stale)["receipt"], c["receipt"]);
        assert_eq!(fs::read(&p).unwrap(), bytes);
    }
    #[test]
    fn fence_checks_hash_base_resource_and_does_not_initialize_missing_authority() {
        let (_d, p, s) = setup();
        let old = intent_for(&s, "held", json!({"homePage":"A"}));
        let sealed = call(&p, "fence", &old);
        let bytes = fs::read(&p).unwrap();
        for changed in [
            intent_for(&s, "held", json!({"homePage":"B"})),
            intent_for(&sealed, "held", json!({"homePage":"A"})),
        ] {
            assert!(transaction(&p, &json!({"action":"fence","intent":changed})).is_err());
            assert!(transaction(&p, &json!({"action":"execute","intent":changed})).is_err());
        }
        let mut invalid = old.clone();
        invalid["commandHash"] = json!("f".repeat(64));
        assert!(transaction(&p, &json!({"action":"fence","intent":invalid})).is_err());
        let mut foreign = s.clone();
        foreign["authority"]["resource"] = json!("f".repeat(32));
        let foreign = intent_for(&foreign, "foreign", json!({"homePage":"B"}));
        assert!(call(&p, "fence", &foreign)["receipt"].is_null());
        assert_eq!(fs::read(&p).unwrap(), bytes);
        fs::remove_file(&p).unwrap();
        assert!(call(&p, "fence", &old)["receipt"].is_null());
        assert!(!p.exists());
    }
    #[test]
    fn execution_and_fence_race_have_one_immutable_terminal_result() {
        for _ in 0..12 {
            let (_d, p, s) = setup();
            let i = intent_for(&s, "race", json!({"homePage":"A"}));
            let (p2, i2) = (p.clone(), i.clone());
            let thread = std::thread::spawn(move || call(&p2, "fence", &i2));
            let executed = call(&p, "execute", &i);
            let fenced = thread.join().unwrap();
            assert_eq!(executed["receipt"], fenced["receipt"]);
            assert_eq!(fenced["authority"]["generation"], 1);
            match fenced["receipt"]["outcome"].as_str().unwrap() {
                "applied" => assert_eq!(fenced["settings"]["homePage"], "A"),
                "fenced" => assert!(fenced["settings"].get("homePage").is_none()),
                _ => panic!("unexpected terminal"),
            }
        }
    }
    #[test]
    fn failed_fence_keeps_original_bytes_and_can_be_retried_after_disk_recovery() {
        use std::os::unix::fs::PermissionsExt;
        let (d, p, s) = setup();
        let i = intent_for(&s, "held", json!({"homePage":"A"}));
        let bytes = fs::read(&p).unwrap();
        assert_ne!(
            unsafe { libc::geteuid() },
            0,
            "permission failure requires an unprivileged test process"
        );
        fs::set_permissions(d.path(), fs::Permissions::from_mode(0o500)).unwrap();
        let failed = transaction(&p, &json!({"action":"fence","intent":i}));
        fs::set_permissions(d.path(), fs::Permissions::from_mode(0o700)).unwrap();
        assert!(failed.is_err());
        assert_eq!(fs::read(&p).unwrap(), bytes);
        assert!(call(&p, "query", &i)["receipt"].is_null());
        assert_eq!(call(&p, "fence", &i)["receipt"]["outcome"], "fenced");
    }
    #[test]
    fn full_history_or_exhausted_generation_never_removes_receipts_to_fence() {
        let (_d, p, s) = setup();
        let i = intent_for(&s, "held", json!({"homePage":"A"}));
        let mut root = load(&p).unwrap();
        for n in 0..16384 {
            let id = format!("kept-{n}");
            root[META]["receipts"][&id] = json!({"requestID":id,"resource":s["authority"]["resource"],"commandHash":"a".repeat(64),"base":n,"generation":n+1,"outcome":"applied"});
        }
        root[META]["generation"] = json!(16384);
        store(&p, &root).unwrap();
        let before = fs::read(&p).unwrap();
        assert!(transaction(&p, &json!({"action":"fence","intent":i})).is_err());
        assert_eq!(fs::read(&p).unwrap(), before);
        root[META]["receipts"] = json!({});
        root[META]["generation"] = json!(9_007_199_254_740_991u64);
        store(&p, &root).unwrap();
        let before = fs::read(&p).unwrap();
        assert!(transaction(&p, &json!({"action":"fence","intent":i})).is_err());
        assert_eq!(fs::read(&p).unwrap(), before);
    }
}
