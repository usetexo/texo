//! Lossless, content-addressed request snapshots. Export materializes ordinary
//! JSON so existing offline viewers and shared reports need no special reader.
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::{io::Write, os::unix::fs::OpenOptionsExt, path::Path};
const MARKER: &str = "ctx_request_storage";

pub fn pack(directory: &Path, body: Value) -> Result<Value> {
    if serde_json::to_vec(&body)?.len() < 16 * 1024 {
        return Ok(body);
    }
    let objects = directory.join("request-objects");
    crate::workspace::private_dir(&objects)?;
    let mut envelope = body;
    let mut arrays = serde_json::Map::new();
    for key in ["messages", "input", "tools", "system"] {
        let Some(items) = envelope.get(key).and_then(Value::as_array) else {
            continue;
        };
        // Tool schemas are a stable unit. One object avoids dozens of fsyncs
        // on the first request while messages still deduplicate individually.
        let items = if key == "tools" {
            std::slice::from_ref(&envelope[key])
        } else {
            items.as_slice()
        };
        let mut refs = vec![];
        for item in items {
            let bytes = serde_json::to_vec(item)?;
            let hash = crate::tools::text_hash(std::str::from_utf8(&bytes)?);
            let dest = objects.join(format!("{hash}.json"));
            if !dest.exists() {
                let mut temp = tempfile::NamedTempFile::new_in(&objects)?;
                temp.write_all(&bytes)?;
                temp.as_file().sync_all()?;
                if let Err(e) = temp.persist_noclobber(&dest) {
                    if e.error.kind() != std::io::ErrorKind::AlreadyExists {
                        return Err(e.error.into());
                    }
                }
            }
            if !std::fs::symlink_metadata(&dest)?.is_file() {
                bail!("Request object is not a regular file");
            }
            refs.push(Value::String(hash));
        }
        arrays.insert(key.into(), Value::Array(refs));
    }
    for key in arrays.keys() {
        envelope.as_object_mut().unwrap().remove(key);
    }
    Ok(json!({MARKER:1,"body":envelope,"arrays":arrays,"whole_fields":["tools"]}))
}

/// Validate every reference and content hash. Never resolve arbitrary paths
/// supplied by an imported/corrupted diagnostic file.
pub fn unpack(directory: &Path, stored: Value) -> Result<Value> {
    if stored.get(MARKER).is_none() {
        return Ok(stored);
    }
    if stored[MARKER] != 1 {
        bail!("Unsupported request storage version");
    }
    if !std::fs::symlink_metadata(directory.join("request-objects"))?.is_dir() {
        bail!("Request object directory is not a regular directory");
    }
    let mut body = stored["body"]
        .as_object()
        .context("Missing request body")?
        .clone();
    let arrays = stored["arrays"]
        .as_object()
        .context("Missing request arrays")?;
    let mut total = 0u64;
    for (key, refs) in arrays {
        if !matches!(key.as_str(), "messages" | "input" | "tools" | "system")
            || body.contains_key(key)
        {
            bail!("Invalid request field");
        }
        let mut values: Vec<Value> = vec![];
        for reference in refs.as_array().context("Invalid request references")? {
            let hash = reference.as_str().context("Invalid request object ID")?;
            if hash.len() != 64
                || !hash
                    .bytes()
                    .all(|c| c.is_ascii_digit() || (b'a'..=b'f').contains(&c))
            {
                bail!("Invalid request object ID");
            }
            let path = directory
                .join("request-objects")
                .join(format!("{hash}.json"));
            let file = std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
                .open(path)?;
            let meta = file.metadata()?;
            total = total.saturating_add(meta.len());
            if !meta.is_file() || total > 256 * 1024 * 1024 {
                bail!("Invalid or oversized request object");
            }
            use std::io::Read;
            let mut bytes = vec![];
            file.take(meta.len() + 1).read_to_end(&mut bytes)?;
            if crate::tools::text_hash(std::str::from_utf8(&bytes)?) != hash {
                bail!("Request object hash mismatch");
            }
            values.push(serde_json::from_slice(&bytes)?);
        }
        let whole = stored["whole_fields"]
            .as_array()
            .is_some_and(|fields| fields.iter().any(|f| f == key));
        if whole {
            if key != "tools" || values.len() != 1 || !values[0].is_array() {
                bail!("Invalid whole request field");
            }
            body.insert(key.clone(), values.remove(0));
        } else {
            body.insert(key.clone(), Value::Array(values));
        }
    }
    Ok(Value::Object(body))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn deduplicates_and_roundtrips_multimodal_and_responses_requests() {
        let dir = tempfile::tempdir().unwrap();
        let text = "中文 source data ".repeat(5000);
        for key in ["messages", "input", "system"] {
            let body = json!({"model":"fixture",key:[{"role":"user","content":[{"type":"text","text":text},{"type":"image_url","image_url":{"url":"data:image/png;base64,fixture"}}]}],"tools":[{"name":"read"}]});
            let first = pack(dir.path(), body.clone()).unwrap();
            let n = std::fs::read_dir(dir.path().join("request-objects"))
                .unwrap()
                .count();
            assert_eq!(unpack(dir.path(), first).unwrap(), body);
            let stored = pack(dir.path(), body.clone()).unwrap();
            assert!(serde_json::to_vec(&stored).unwrap().len() < 1024);
            assert_eq!(
                n,
                std::fs::read_dir(dir.path().join("request-objects"))
                    .unwrap()
                    .count()
            );
            assert_eq!(unpack(dir.path(), stored).unwrap(), body);
        }
    }
    #[test]
    fn refuses_corrupt_missing_and_escaping_objects() {
        let dir = tempfile::tempdir().unwrap();
        let stored = pack(dir.path(), json!({"messages":[{"text":"a".repeat(20000)}]})).unwrap();
        let hash = stored["arrays"]["messages"][0].as_str().unwrap();
        let path = dir
            .path()
            .join("request-objects")
            .join(format!("{hash}.json"));
        std::fs::write(&path, b"{}").unwrap();
        assert!(unpack(dir.path(), stored.clone()).is_err());
        std::fs::remove_file(path).unwrap();
        assert!(unpack(dir.path(), stored.clone()).is_err());
        let mut bad = stored;
        bad["arrays"]["messages"][0] = "../../escape".into();
        assert!(unpack(dir.path(), bad).is_err());
    }
    #[test]
    fn refuses_symlinked_object_directory() {
        let dir = tempfile::tempdir().unwrap();
        let stored = pack(dir.path(), json!({"messages":[{"text":"a".repeat(20000)}]})).unwrap();
        let objects = dir.path().join("request-objects");
        let moved = dir.path().join("moved");
        std::fs::rename(&objects, &moved).unwrap();
        std::os::unix::fs::symlink(moved, objects).unwrap();
        assert!(unpack(dir.path(), stored).is_err());
    }
}
