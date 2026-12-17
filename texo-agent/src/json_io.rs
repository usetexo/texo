//! Batch JSON fragments before writing to a file. Callers still own fsync and publication.
use serde::Serialize;
use std::io::{BufWriter, Write};

pub fn write(writer: impl Write, value: &impl Serialize) -> std::io::Result<()> {
    // Snapshots are sequential disk writes; batch beyond the default 8 KiB to
    // avoid thousands of file writes while holding the session store lock.
    let mut buffered = BufWriter::with_capacity(64 * 1024, writer);
    serde_json::to_writer(&mut buffered, value)?;
    // Drop ignores write errors; explicitly flush before the caller syncs or renames.
    buffered.flush()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[derive(Default)]
    struct CountingWriter {
        bytes: Vec<u8>,
        writes: usize,
    }
    impl Write for CountingWriter {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.writes += 1;
            self.bytes.extend_from_slice(bytes);
            Ok(bytes.len())
        }
        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn batches_escaped_history_without_changing_bytes() {
        let value =
            json!({"history": vec!["中文\n\"quoted\"\t\\path"; 8192], "queued": ["continue"]});
        let mut direct = CountingWriter::default();
        serde_json::to_writer(&mut direct, &value).unwrap();
        let mut buffered = CountingWriter::default();
        write(&mut buffered, &value).unwrap();
        assert_eq!(buffered.bytes, direct.bytes);
        assert!(
            buffered.writes * 100 < direct.writes,
            "buffered={} direct={}",
            buffered.writes,
            direct.writes
        );
        let mut small = CountingWriter::default();
        write(&mut small, &json!({"queued": []})).unwrap();
        assert_eq!(small.bytes, br#"{"queued":[]}"#);
        assert_eq!(small.writes, 1);
    }

    #[test]
    fn reports_errors_when_flushing_the_final_bytes() {
        struct FailingWriter;
        impl Write for FailingWriter {
            fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
                Err(std::io::Error::other("disk write failed"))
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        assert!(write(FailingWriter, &json!({"queued": ["keep"]})).is_err());
    }

    #[test]
    #[ignore = "local disk benchmark; optionally set TEXO_PERSISTENCE_BENCH_INPUT to a JSON snapshot"]
    fn snapshot_disk_benchmark() {
        let value: serde_json::Value = match std::env::var_os("TEXO_PERSISTENCE_BENCH_INPUT") {
            Some(path) => serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap(),
            None => {
                json!({"messages": vec![json!({"role":"tool", "text":"line\n\"quoted\"\\path\t中文".repeat(64)}); 8192]})
            }
        };
        let dir = tempfile::tempdir().unwrap();
        for buffered in [false, true] {
            let mut file = std::fs::File::create(dir.path().join("snapshot.json")).unwrap();
            let start = std::time::Instant::now();
            if buffered {
                write(&mut file, &value).unwrap();
            } else {
                serde_json::to_writer(&mut file, &value).unwrap();
            }
            file.sync_all().unwrap();
            let elapsed = start.elapsed();
            let bytes = std::fs::read(dir.path().join("snapshot.json")).unwrap();
            assert_eq!(
                serde_json::from_slice::<serde_json::Value>(&bytes).unwrap(),
                value
            );
            eprintln!(
                "buffered={buffered} bytes={} elapsed_ms={}",
                bytes.len(),
                elapsed.as_millis()
            );
        }
    }
}
