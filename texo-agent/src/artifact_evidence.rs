//! Endpoint observations of explicitly declared command inputs. These bind notes
//! to observed bytes, not to arbitrary command semantics or build provenance.
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, HashSet},
    future::Future,
    io::Read,
    os::unix::fs::OpenOptionsExt,
    path::Path,
};

const MAX_PATHS: usize = 32;
const MAX_BYTES: u64 = 128 * 1024 * 1024;

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct FileObservation {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sha256: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

pub type Snapshot = BTreeMap<String, FileObservation>;

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct Observation {
    pub before: Snapshot,
    pub after: Snapshot,
}

impl Observation {
    pub fn stable_hash(&self, path: &str) -> Result<&str> {
        let before = self
            .before
            .get(path)
            .context("Path was not declared for this command")?;
        let after = self
            .after
            .get(path)
            .context("Path has no command-end observation")?;
        if before.error.is_some() || after.error.is_some() {
            bail!("Declared file could not be observed at both execution endpoints");
        }
        let hash = before
            .sha256
            .as_deref()
            .context("Missing command-start hash")?;
        if after.sha256.as_deref() != Some(hash) {
            bail!("Declared file changed between command execution endpoints");
        }
        Ok(hash)
    }
}

pub fn capture(root: &Path, paths: &[String]) -> Snapshot {
    let mut consumed = 0u64;
    paths
        .iter()
        .map(|path| {
            let hash = (|| -> Result<String> {
                let resolved = crate::tools::resolve(root, path, false)?;
                let file = std::fs::OpenOptions::new()
                    .read(true)
                    .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW)
                    .open(resolved)?;
                if !file.metadata()?.is_file() {
                    bail!("Declared artifact must be a regular file");
                }
                let remaining = MAX_BYTES.saturating_sub(consumed);
                let mut reader = file.take(remaining + 1);
                let mut digest = Sha256::new();
                let mut buf = [0u8; 8192];
                loop {
                    let count = reader.read(&mut buf)?;
                    if count == 0 {
                        break;
                    }
                    consumed += count as u64;
                    if consumed > MAX_BYTES {
                        bail!("Artifact snapshot exceeds 128 MiB total read budget");
                    }
                    digest.update(&buf[..count]);
                }
                Ok(format!("{:x}", digest.finalize()))
            })();
            let observation = match hash {
                Ok(hash) => FileObservation {
                    sha256: Some(hash),
                    error: None,
                },
                Err(error) => FileObservation {
                    sha256: None,
                    error: Some(error.to_string()),
                },
            };
            (path.clone(), observation)
        })
        .collect()
}

pub async fn observe<F>(root: &Path, args: &Value, run: F) -> Result<Value>
where
    F: Future<Output = Result<Value>>,
{
    let Some(value) = args.get("artifact_paths") else {
        return run.await;
    };
    let paths: Vec<String> = serde_json::from_value(value.clone())?;
    let mut seen = HashSet::new();
    if paths.is_empty()
        || paths.len() > MAX_PATHS
        || paths
            .iter()
            .any(|p| p.trim().is_empty() || p.len() > 2048 || !seen.insert(p))
    {
        bail!(
            "artifact_paths requires 1–32 unique nonblank workspace file paths, at most 2048 bytes each"
        );
    }
    let before = capture(root, &paths);
    let mut result = run.await?;
    let after = capture(root, &paths);
    let observation = Observation { before, after };
    let status = if paths
        .iter()
        .all(|path| observation.stable_hash(path).is_ok())
    {
        "unchanged_at_endpoints"
    } else {
        "changed_or_unavailable"
    };
    result["artifact_observation"] = json!({"before":observation.before,"after":observation.after,
        "status":status,"max_bytes_per_snapshot":MAX_BYTES,
        "runtime_verified":"Declared workspace file bytes at command endpoints only; not file usage, stability during execution, build identity or test sufficiency"});
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::Call;

    #[tokio::test]
    async fn command_endpoints_capture_changes_and_legacy_commands_stay_plain() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::write(root.join("input.txt"), "before").unwrap();
        let mut call = Call {
            id: "run".into(),
            name: "shell".into(),
            arguments: json!({"command":"cat input.txt", "timeout_seconds":5,"artifact_paths":["input.txt"]}),
        };
        let read = crate::tools::execute(&root, &call).await.unwrap();
        assert_eq!(read["stdout"], "before");
        let observed: Observation =
            serde_json::from_value(read["artifact_observation"].clone()).unwrap();
        assert_eq!(
            observed.stable_hash("input.txt").unwrap(),
            crate::tools::text_hash("before")
        );
        call.arguments["command"] = "printf after > input.txt".into();
        let changed = crate::tools::execute(&root, &call).await.unwrap();
        assert_eq!(changed["ok"], true);
        let observed: Observation =
            serde_json::from_value(changed["artifact_observation"].clone()).unwrap();
        assert!(observed.stable_hash("input.txt").is_err());
        call.arguments
            .as_object_mut()
            .unwrap()
            .remove("artifact_paths");
        let legacy = crate::tools::execute(&root, &call).await.unwrap();
        assert!(legacy.get("artifact_observation").is_none());
    }

    #[tokio::test]
    async fn invalid_declarations_do_not_execute_and_unavailable_files_are_not_stable() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        for paths in [json!([]), json!(["a", "a"]), json!([""]), json!([1])] {
            let executed = std::cell::Cell::new(false);
            let result = observe(&root, &json!({"artifact_paths":paths}), async {
                executed.set(true);
                Ok(json!({"ok":true}))
            })
            .await;
            assert!(result.is_err());
            assert!(!executed.get());
        }
        let outside = tempfile::NamedTempFile::new().unwrap();
        let paths = vec![
            outside.path().to_string_lossy().into_owned(),
            "missing".into(),
            ".".into(),
        ];
        let snapshot = capture(&root, &paths);
        assert!(
            snapshot
                .values()
                .all(|entry| entry.sha256.is_none() && entry.error.is_some())
        );
        let fifo =
            std::ffi::CString::new(root.join("fifo").as_os_str().as_encoded_bytes()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
        assert!(capture(&root, &["fifo".into()])["fifo"].error.is_some());
    }

    #[test]
    fn snapshot_read_budget_cannot_be_claimed_as_a_hash() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let file = std::fs::File::create(root.join("large")).unwrap();
        file.set_len(MAX_BYTES + 1).unwrap();
        let snapshot = capture(&root, &["large".into()]);
        assert!(snapshot["large"].sha256.is_none());
        assert!(
            snapshot["large"]
                .error
                .as_deref()
                .unwrap()
                .contains("budget")
        );
    }
}
