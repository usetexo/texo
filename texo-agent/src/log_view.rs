//! Offline diagnostics viewer. All untrusted log strings are rendered with textContent.
use anyhow::Result;
use base64::{Engine, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use std::{io::Write, os::unix::fs::OpenOptionsExt, path::Path};
pub fn write(root: &Path) -> Result<()> {
    fn read(directory: &Path, source: &str, all: &mut Vec<Value>) -> Result<()> {
        let trace = directory.join("diagnostics/trace.jsonl");
        let path = if trace.exists() {
            trace
        } else {
            directory.join("events.jsonl")
        };
        if path.exists() {
            for line in std::fs::read_to_string(&path)?.lines() {
                match serde_json::from_str::<Value>(line) {
                    Ok(mut entry)=>{if entry.get("kind").is_none(){entry=json!({"timestamp_ms":entry["timestamp_ms"],"kind":"event","data":entry});}entry["source"]=source.into();all.push(entry);},
                    Err(_)=>all.push(json!({"kind":"export_warning","source":source,"data":{"message":"A partial or invalid log line is preserved in the original JSONL file."}})),
                }
            }
        }
        Ok(())
    }
    let mut rows = vec![];
    read(root, "main", &mut rows)?;
    if root.join("workers").exists() {
        for entry in std::fs::read_dir(root.join("workers"))? {
            let entry = entry?;
            if entry.file_type()?.is_dir() {
                read(
                    &entry.path(),
                    &entry.file_name().to_string_lossy(),
                    &mut rows,
                )?;
            }
        }
    }
    rows.sort_by_key(|r| r["timestamp_ms"].as_u64().unwrap_or(0));
    let payload = STANDARD.encode(serde_json::to_vec(&rows)?);
    let html = include_str!("log_view.html").replace("__TRACE_BASE64__", &payload);
    let mut file = std::fs::OpenOptions::new()
        .create_new(true)
        .write(true)
        .mode(0o600)
        .open(root.join("index.html"))?;
    file.write_all(html.as_bytes())?;
    file.sync_all()?;
    Ok(())
}
