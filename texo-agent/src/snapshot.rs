//! Atomic runtime headers plus immutable, content-addressed history chunks.
//! Existing chunks stay available to concurrent forks/readers of older headers.
use crate::{message_history::MessageHistory, trace::Trace};
use anyhow::{bail, Context, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::{
    fs::{File, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::Path,
};

const MARKER: &str = "ctx_state_storage";
const DIRECTORY: &str = "state-chunks";
// Batch newly observed history into bounded sequential writes. Existing chunks
// are never filled or rewritten when a later save appends more messages.
const CHUNK_BYTES: usize = 256 * 1024;

#[derive(Clone, Serialize, Deserialize)]
struct Chunk {
    hash: String,
    count: usize,
}
struct CachedChunk {
    reference: Chunk,
    start: usize,
}
#[derive(Default)]
pub struct Cache {
    fingerprints: Vec<[u8; 32]>,
    chunks: Vec<CachedChunk>,
    redaction: Option<[u8; 32]>,
}
fn digest(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}
fn sync_directory(path: &Path) -> Result<()> {
    Ok(File::open(path)?.sync_all()?)
}

fn read_chunk(directory: &Path, reference: &Chunk) -> Result<Vec<Value>> {
    if reference.hash.len() != 64
        || !reference
            .hash
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        bail!("Invalid session history chunk ID");
    }
    if !std::fs::symlink_metadata(directory)?.is_dir() {
        bail!("Session history directory is not a regular directory");
    }
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(directory.join(format!("{}.json", reference.hash)))?;
    let meta = file.metadata()?;
    if !meta.is_file() {
        bail!("Session history chunk is not a regular file");
    }
    let mut bytes = Vec::new();
    file.take(meta.len().saturating_add(1))
        .read_to_end(&mut bytes)?;
    if digest(&bytes) != reference.hash {
        bail!("Session history chunk hash mismatch");
    }
    let values: Vec<Value> = serde_json::from_slice(&bytes)?;
    if values.len() != reference.count {
        bail!("Session history chunk count mismatch");
    }
    Ok(values)
}

/// Legacy snapshots remain readable. A packed header alone cannot deserialize
/// as an old State (messages is absent), preventing silent history loss on downgrade.
pub fn load(path: &Path) -> Result<Value> {
    let mut value: Value = serde_json::from_slice(&std::fs::read(path)?)?;
    if value.get(MARKER).is_none() {
        return Ok(value);
    }
    if value[MARKER] != 1 || value.get("messages").is_some() {
        bail!("Unsupported session snapshot format");
    }
    let chunks: Vec<Chunk> = serde_json::from_value(
        value
            .get("message_chunks")
            .context("Missing session history index")?
            .clone(),
    )?;
    let directory = path
        .parent()
        .context("Missing session directory")?
        .join(DIRECTORY);
    let mut messages = Vec::new();
    for chunk in chunks {
        messages.extend(read_chunk(&directory, &chunk)?);
    }
    let object = value
        .as_object_mut()
        .context("Invalid session snapshot header")?;
    object.remove(MARKER);
    object.remove("message_chunks");
    object.insert("messages".into(), Value::Array(messages));
    Ok(value)
}

fn store_chunk(directory: &Path, bytes: &[u8], count: usize) -> Result<Chunk> {
    let reference = Chunk {
        hash: digest(bytes),
        count,
    };
    let path = directory.join(format!("{}.json", reference.hash));
    if path.exists() {
        read_chunk(directory, &reference)?;
        return Ok(reference);
    }
    let mut file = tempfile::NamedTempFile::new_in(directory)?;
    file.write_all(bytes)?;
    file.as_file().sync_all()?;
    match file.persist_noclobber(&path) {
        Ok(_) => {}
        Err(error) if error.error.kind() == std::io::ErrorKind::AlreadyExists => {
            read_chunk(directory, &reference)?;
        }
        Err(error) => return Err(error.error.into()),
    }
    Ok(reference)
}

impl Cache {
    pub fn save(
        &mut self,
        directory: &Path,
        mut header: Value,
        messages: &MessageHistory,
        trace: Option<&Trace>,
    ) -> Result<()> {
        let objects = directory.join(DIRECTORY);
        crate::workspace::private_dir(&objects)?;
        let redaction = trace.map(Trace::redaction_version);
        let fingerprints = messages.fingerprints();
        let mut chunks = Vec::new();
        let mut position = 0;
        let mut old = self.chunks.iter().peekable();
        let mut written = false;
        while position < messages.len() {
            while old
                .peek()
                .is_some_and(|chunk| chunk.start + chunk.reference.count <= position)
            {
                old.next();
            }
            if let Some(chunk) = old.peek().filter(|chunk| chunk.start == position) {
                let end = position.saturating_add(chunk.reference.count);
                if redaction == self.redaction
                    && end <= messages.len()
                    && self.fingerprints.get(position..end) == fingerprints.get(position..end)
                {
                    chunks.push(CachedChunk {
                        reference: chunk.reference.clone(),
                        start: position,
                    });
                    position = end;
                    old.next();
                    continue;
                }
            }
            // Stop at the next old boundary so an edited chunk does not force
            // unrelated later chunks through serialization or credential redaction.
            let end = old
                .peek()
                .map(|chunk| {
                    if chunk.start > position {
                        chunk.start
                    } else {
                        chunk.start + chunk.reference.count
                    }
                })
                .unwrap_or(messages.len())
                .min(messages.len());
            let start = position;
            let mut bytes = vec![b'['];
            while position < end {
                let value = serde_json::to_value(&messages[position])?;
                let value = if let Some(trace) = trace {
                    trace.redact_json(value)
                } else {
                    value
                };
                let item = serde_json::to_vec(&value)?;
                if position > start && bytes.len().saturating_add(item.len()) > CHUNK_BYTES {
                    break;
                }
                if position > start {
                    bytes.push(b',');
                }
                bytes.extend_from_slice(&item);
                position += 1;
            }
            bytes.push(b']');
            chunks.push(CachedChunk {
                reference: store_chunk(&objects, &bytes, position - start)?,
                start,
            });
            written = true;
        }
        if written {
            sync_directory(&objects)?;
        }
        if let Some(trace) = trace {
            header = trace.redact_json(header);
        }
        header[MARKER] = json!(1);
        header["message_chunks"] = serde_json::to_value(
            chunks
                .iter()
                .map(|chunk| &chunk.reference)
                .collect::<Vec<_>>(),
        )?;
        let path = directory.join("texo-agent-state.json.tmp");
        let mut file = File::create(&path)?;
        file.set_permissions(std::fs::Permissions::from_mode(0o600))?;
        crate::json_io::write(&mut file, &header)?;
        file.sync_all()?;
        std::fs::rename(path, directory.join("texo-agent-state.json"))?;
        sync_directory(directory)?;
        self.fingerprints = fingerprints;
        self.chunks = chunks;
        self.redaction = redaction;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::Message;
    use std::collections::BTreeMap;
    fn files(directory: &Path) -> BTreeMap<String, (u64, std::time::SystemTime)> {
        std::fs::read_dir(directory.join(DIRECTORY))
            .unwrap()
            .map(|entry| {
                let entry = entry.unwrap();
                let meta = entry.metadata().unwrap();
                (
                    entry.file_name().to_string_lossy().into_owned(),
                    (meta.len(), meta.modified().unwrap()),
                )
            })
            .collect()
    }
    fn header() -> Value {
        json!({"version":1,"cwd":"/workspace","queued":[],"pending":[],"title":"work"})
    }
    fn history() -> MessageHistory {
        (0..80)
            .map(|i| {
                Message::text(
                    "assistant",
                    format!("{i}:中文\n\"quoted\"\\path {}", "content ".repeat(1024)),
                )
            })
            .collect()
    }
    #[test]
    fn legacy_and_chunked_values_roundtrip_without_changing_history_or_metadata() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("texo-agent-state.json");
        let messages = history();
        let mut expected = header();
        expected["messages"] = json!(messages);
        std::fs::write(&path, serde_json::to_vec(&expected).unwrap()).unwrap();
        assert_eq!(load(&path).unwrap(), expected);
        let mut cache = Cache::default();
        cache.save(temp.path(), header(), &messages, None).unwrap();
        let packed: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert!(packed.get("messages").is_none());
        assert_eq!(load(&path).unwrap(), expected);
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }
    #[test]
    fn unchanged_history_is_not_rewritten_and_appending_only_stores_new_content() {
        let temp = tempfile::tempdir().unwrap();
        let mut cache = Cache::default();
        let mut messages = history();
        cache.save(temp.path(), header(), &messages, None).unwrap();
        let before = files(temp.path());
        let old_header = temp.path().join("old.json");
        std::fs::copy(temp.path().join("texo-agent-state.json"), &old_header).unwrap();
        let mut metadata = header();
        metadata["title"] = "renamed".into();
        cache
            .save(temp.path(), metadata.clone(), &messages, None)
            .unwrap();
        assert_eq!(files(temp.path()), before);
        messages.push(Message::text("user", "Please continue."));
        cache.save(temp.path(), metadata, &messages, None).unwrap();
        let after = files(temp.path());
        for (name, stamp) in &before {
            assert_eq!(after.get(name), Some(stamp));
        }
        let added = after
            .iter()
            .filter(|(name, _)| !before.contains_key(*name))
            .collect::<Vec<_>>();
        assert_eq!(added.len(), 1);
        assert!(added[0].1 .0 < 1024);
        assert_eq!(load(&old_header).unwrap()["messages"], json!(history()));
        assert_eq!(
            load(&temp.path().join("texo-agent-state.json")).unwrap()["messages"],
            json!(messages)
        );
    }
    #[test]
    fn historical_edits_truncation_and_new_credentials_invalidate_the_right_chunks() {
        let temp = tempfile::tempdir().unwrap();
        let mut cache = Cache::default();
        let mut messages = history();
        messages[0].text.push_str(" future-secret");
        messages[1].text.push_str(" already-known-secret");
        let trace = Trace::open_internal(temp.path(), &crate::config::Config::default()).unwrap();
        trace.secret("already-known-secret");
        cache
            .save(temp.path(), header(), &messages, Some(&trace))
            .unwrap();
        for path in std::fs::read_dir(temp.path().join(DIRECTORY)).unwrap() {
            assert!(!std::fs::read_to_string(path.unwrap().path())
                .unwrap()
                .contains("already-known-secret"));
        }
        let before = files(temp.path());
        messages[1].response_scope = Some("new scope".into());
        cache
            .save(temp.path(), header(), &messages, Some(&trace))
            .unwrap();
        assert!(files(temp.path()).len() <= before.len() + 2);
        let value = load(&temp.path().join("texo-agent-state.json")).unwrap();
        assert_eq!(value["messages"], trace.redact_json(json!(messages)));
        trace.secret("future-secret");
        cache
            .save(temp.path(), header(), &messages, Some(&trace))
            .unwrap();
        assert!(!load(&temp.path().join("texo-agent-state.json"))
            .unwrap()
            .to_string()
            .contains("future-secret"));
        messages.truncate(3);
        cache
            .save(temp.path(), header(), &messages, Some(&trace))
            .unwrap();
        assert_eq!(
            load(&temp.path().join("texo-agent-state.json")).unwrap()["messages"]
                .as_array()
                .unwrap()
                .len(),
            3
        );
        messages.clear();
        cache
            .save(temp.path(), header(), &messages, Some(&trace))
            .unwrap();
        assert_eq!(
            load(&temp.path().join("texo-agent-state.json")).unwrap()["messages"],
            json!([])
        );
    }
    #[test]
    fn failed_publication_keeps_the_old_durable_header_and_can_be_retried() {
        let temp = tempfile::tempdir().unwrap();
        let mut cache = Cache::default();
        let mut messages = history();
        cache.save(temp.path(), header(), &messages, None).unwrap();
        let path = temp.path().join("texo-agent-state.json");
        let original = std::fs::read(&path).unwrap();
        std::fs::create_dir(temp.path().join("texo-agent-state.json.tmp")).unwrap();
        messages.push(Message::text("user", "new queued work"));
        assert!(cache.save(temp.path(), header(), &messages, None).is_err());
        assert_eq!(std::fs::read(&path).unwrap(), original);
        assert_eq!(load(&path).unwrap()["messages"], json!(history()));
        std::fs::remove_dir(temp.path().join("texo-agent-state.json.tmp")).unwrap();
        cache.save(temp.path(), header(), &messages, None).unwrap();
        assert_eq!(load(&path).unwrap()["messages"], json!(messages));
    }
    #[test]
    fn missing_corrupt_symlinked_and_escaping_chunks_are_rejected() {
        for failure in [
            "missing",
            "corrupt",
            "symlink",
            "escape",
            "count",
            "version",
            "directory",
        ] {
            let temp = tempfile::tempdir().unwrap();
            let mut cache = Cache::default();
            cache.save(temp.path(), header(), &history(), None).unwrap();
            let path = temp.path().join("texo-agent-state.json");
            let mut value: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
            let chunk = temp.path().join(DIRECTORY).join(format!(
                "{}.json",
                value["message_chunks"][0]["hash"].as_str().unwrap()
            ));
            match failure {
                "missing" => std::fs::remove_file(&chunk).unwrap(),
                "corrupt" => std::fs::write(&chunk, b"[]").unwrap(),
                "symlink" => {
                    let moved = temp.path().join("moved.json");
                    std::fs::rename(&chunk, &moved).unwrap();
                    std::os::unix::fs::symlink(moved, &chunk).unwrap();
                }
                "escape" => value["message_chunks"][0]["hash"] = "../../escape".into(),
                "count" => value["message_chunks"][0]["count"] = 9999.into(),
                "version" => value[MARKER] = 2.into(),
                "directory" => {
                    let moved = temp.path().join("moved");
                    std::fs::rename(temp.path().join(DIRECTORY), &moved).unwrap();
                    std::os::unix::fs::symlink(moved, temp.path().join(DIRECTORY)).unwrap();
                }
                _ => unreachable!(),
            }
            std::fs::write(&path, serde_json::to_vec(&value).unwrap()).unwrap();
            assert!(load(&path).is_err(), "{failure}");
        }
    }
}
