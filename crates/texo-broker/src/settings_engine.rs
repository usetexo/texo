//! Engine-owned atomic `settings.json` authority (M3).
//!
//! Uses the same `settings.lock` flock convention as `SettingsTransactions.swift`
//! and `texo-cli/src/settings_transactions.rs`, preserving unknown keys on merge.

use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use anyhow::{Context, Result, bail};
use rustix::fs::{FlockOperation, flock};
use serde_json::{Map, Value};

pub struct SettingsEngine {
    root: PathBuf,
    guard: Mutex<u64>,
}

impl SettingsEngine {
    pub fn new(root: PathBuf) -> Self {
        Self {
            root,
            guard: Mutex::new(0),
        }
    }

    pub fn get(&self) -> Result<(Value, u64)> {
        let rev = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        let value = read_settings_at(&self.root)?;
        Ok((value, *rev))
    }

    pub fn patch(&self, patch: &Value) -> Result<(Value, u64)> {
        let incoming = patch
            .as_object()
            .context("settings patch must be a JSON object")?;
        let mut rev = self.guard.lock().unwrap_or_else(|e| e.into_inner());
        let updated = patch_settings_at(&self.root, incoming)?;
        *rev += 1;
        Ok((updated, *rev))
    }
}

fn acquire_lock(root: &Path) -> Result<File> {
    fs::create_dir_all(root)?;
    let lock_path = root.join("settings.lock");
    let file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .with_context(|| format!("open {}", lock_path.display()))?;
    flock(&file, FlockOperation::LockExclusive)
        .with_context(|| format!("flock {}", lock_path.display()))?;
    Ok(file)
}

pub fn read_settings_at(root: &Path) -> Result<Value> {
    let path = root.join("settings.json");
    match fs::read(&path) {
        Ok(bytes) if !bytes.is_empty() => {
            let value: Value = serde_json::from_slice(&bytes)
                .with_context(|| format!("parse {}", path.display()))?;
            if !value.is_object() {
                bail!("{} must contain a JSON object", path.display());
            }
            Ok(value)
        }
        Ok(_) => Ok(Value::Object(Map::new())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Value::Object(Map::new())),
        Err(e) => Err(e).with_context(|| format!("read {}", path.display())),
    }
}

pub fn patch_settings_at(root: &Path, incoming: &Map<String, Value>) -> Result<Value> {
    let _lock = acquire_lock(root)?;
    let mut current = match read_settings_at(root)? {
        Value::Object(map) => map,
        _ => Map::new(),
    };
    for (k, v) in incoming {
        if v.is_null() {
            current.remove(k);
        } else {
            current.insert(k.clone(), v.clone());
        }
    }
    let updated = Value::Object(current);
    let path = root.join("settings.json");
    let tmp = root.join(format!("settings.json.{}.tmp", std::process::id()));
    let bytes = serde_json::to_vec_pretty(&updated)?;
    {
        let mut f = File::create(&tmp)?;
        f.write_all(&bytes)?;
        f.write_all(b"\n")?;
        f.sync_all()?;
    }
    fs::rename(&tmp, &path).with_context(|| format!("rename to {}", path.display()))?;
    Ok(updated)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn patches_atomically_and_preserves_unknown_keys() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(
            dir.path().join("settings.json"),
            r#"{"homePage":"https://a.test","futureUnknown":[1,2,3]}"#,
        )
        .unwrap();
        let engine = SettingsEngine::new(dir.path().to_path_buf());

        let (v1, rev1) = engine
            .patch(&json!({ "homePage": "https://b.test", "syncWebTabs": true }))
            .unwrap();
        assert_eq!(rev1, 1);
        assert_eq!(v1["homePage"], "https://b.test");
        assert_eq!(v1["syncWebTabs"], true);
        assert_eq!(v1["futureUnknown"], json!([1, 2, 3]));

        let (v2, rev2) = engine.patch(&json!({ "syncWebTabs": null })).unwrap();
        assert_eq!(rev2, 2);
        assert!(v2.get("syncWebTabs").is_none());
        assert_eq!(v2["futureUnknown"], json!([1, 2, 3]));
    }
}
