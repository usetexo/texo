//! Durable source-side creation recovery. The ledger contains metadata only and
//! cannot execute a launch. A missing/uncertain result is always query-only.
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    fs::{self, File, OpenOptions},
    io::Write,
    path::Path,
};

pub fn apply(root: &Path, action: Value) -> Result<Value> {
    fs::create_dir_all(root)?;
    let directory = File::open(root)?;
    rustix::fs::flock(&directory, rustix::fs::FlockOperation::LockExclusive)?;
    let path = root.join("creation-intents.json");
    let mut entries: Vec<Value> = if path.exists() {
        serde_json::from_slice(&fs::read(&path)?)?
    } else {
        vec![]
    };
    let mut changed = false;
    match action["op"].as_str().context("missing intent action")? {
        "pending" => {
            return Ok(json!(
                entries
                    .into_iter()
                    .filter(|e| e["account"] == action["account"])
                    .collect::<Vec<_>>()
            ));
        }
        "prepare" => {
            let mut normalized = action["entry"].clone();
            if let Some(tags) = normalized["tags"].as_array() {
                normalized["tags"] = json!(crate::layout::normalized_tags(
                    tags.iter()
                        .filter_map(Value::as_str)
                        .map(str::to_string)
                        .collect()
                ));
            }
            let entry = &normalized;
            let id = entry["intent"]["requestID"]
                .as_str()
                .context("missing request ID")?;
            ensure!(
                id.len() == 36
                    && id
                        .bytes()
                        .enumerate()
                        .all(|(i, b)| if [8, 13, 18, 23].contains(&i) {
                            b == b'-'
                        } else {
                            b.is_ascii_hexdigit()
                        }),
                "invalid request ID"
            );
            ensure!(
                entry["account"].as_str().is_some_and(|s| !s.is_empty()),
                "missing account scope"
            );
            if let Some(old) = entries.iter().find(|e| e["intent"]["requestID"] == id) {
                ensure!(old == entry, "creation request ID content conflict");
            } else {
                entries.push(entry.clone());
                changed = true;
            }
        }
        "complete" => {
            let before = entries.len();
            entries.retain(|e| e["intent"]["requestID"] != action["requestID"]);
            changed = before != entries.len();
        }
        other => bail!("unknown intent action: {other}"),
    }
    if changed {
        let tmp = path.with_extension("json.tmp");
        let mut options = OpenOptions::new();
        options.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut f = options.open(&tmp)?;
        f.write_all(&serde_json::to_vec(&entries)?)?;
        f.sync_all()?;
        fs::rename(tmp, path)?;
        directory.sync_all()?;
    }
    Ok(json!(entries))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn intent_recovery_is_account_scoped_idempotent_and_never_stores_launches() {
        let root = std::env::temp_dir().join(format!("texo-intents-{}", rand::random::<u128>()));
        let entry = json!({"intent":{"requestID":"c6de4f93-ec77-4816-97d3-1d2c35c2d84e","workspace":"proton"},"account":"a","target":"demo","tags":[]});
        let command = json!({"op":"prepare","entry":entry});
        apply(&root, command.clone()).unwrap();
        apply(&root, command).unwrap();
        assert_eq!(
            apply(&root, json!({"op":"pending","account":"a"}))
                .unwrap()
                .as_array()
                .unwrap()
                .len(),
            1
        );
        assert_eq!(
            apply(&root, json!({"op":"pending","account":"b"})).unwrap(),
            json!([])
        );
        let mut conflict = entry.clone();
        conflict["target"] = json!("other");
        assert!(apply(&root, json!({"op":"prepare","entry":conflict})).is_err());
        assert_eq!(
            apply(&root, json!({"op":"pending","account":"a"})).unwrap(),
            json!([entry])
        );
        apply(
            &root,
            json!({"op":"complete","requestID":"c6de4f93-ec77-4816-97d3-1d2c35c2d84e"}),
        )
        .unwrap();
        assert_eq!(
            apply(&root, json!({"op":"pending","account":"a"})).unwrap(),
            json!([])
        );
        fs::remove_dir_all(root).unwrap();
    }
}
