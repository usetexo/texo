//! Private, redacted diagnostics. The interactive transcript may be bounded; diagnostic
//! artifacts preserve complete accepted model traffic and command stdout/stderr.
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::{
    fs::{File, OpenOptions},
    io::{Read, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::{Instant, SystemTime, UNIX_EPOCH},
};
#[derive(Clone)]
pub struct Trace(Arc<Inner>);
struct Inner {
    dir: PathBuf,
    file: Option<Mutex<File>>,
    session: PathBuf,
    secrets: Mutex<Vec<String>>,
    run: String,
    prefixes: Mutex<std::collections::HashMap<String, RequestPrefix>>,
}
/// Hashes only: diagnostics can compare actual wire prefixes without retaining
/// an additional copy of conversation text. These are observations, not proof of
/// the provider's cache key, eviction, routing or tokenization.
struct RequestPrefix {
    id: String,
    started: Instant,
    finished: Option<Instant>,
    fields: std::collections::BTreeMap<String, String>,
    messages: Vec<String>,
}
impl RequestPrefix {
    fn new(id: &str, body: &Value) -> Self {
        let hash = |v: &Value| crate::tools::text_hash(&v.to_string());
        Self { id: id.into(), started: Instant::now(), finished: None,
            fields: body.as_object().into_iter().flatten()
                .filter(|(k,_)| !matches!(k.as_str(), "messages" | "input"))
                .map(|(k,v)|(k.clone(),hash(v))).collect(),
            messages: body.get("messages").or_else(||body.get("input"))
                .map(|v| if let Some(a)=v.as_array() { a.iter().map(hash).collect() } else { vec![hash(v)] })
                .unwrap_or_default() }
    }
    fn compare(&self, previous: &Self) -> Value {
        let common = self.messages.iter().zip(&previous.messages).take_while(|(a,b)|a==b).count();
        let changed = self.fields.keys().chain(previous.fields.keys()).collect::<std::collections::BTreeSet<_>>()
            .into_iter().filter(|k|self.fields.get(*k)!=previous.fields.get(*k)).collect::<Vec<_>>();
        json!({"previous_request_id":previous.id,"common_prefix_messages":common,
            "first_different_message":(common<self.messages.len().min(previous.messages.len())).then_some(common),
            "previous_messages":previous.messages.len(),"current_messages":self.messages.len(),
            "previous_messages_preserved":common==previous.messages.len(),"changed_request_fields":changed,
            "since_previous_request_ms":previous.started.elapsed().as_millis(),
            "since_previous_response_ms":previous.finished.map(|t|t.elapsed().as_millis()),
            "interpretation":"Local wire comparison only. Matching messages do not guarantee a server cache hit."})
    }
}
tokio::task_local! { pub static CURRENT: Trace; pub static TOOL_ID: String; pub static PURPOSE: &'static str; }
pub fn now_ms() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
}
impl Trace {
    pub fn open(session: &Path, config: &crate::config::Config) -> Result<Self> {
        Self::open_with_diagnostics(session, config, crate::edition::diagnostics_enabled())
    }
    #[cfg(test)]
    pub fn open_internal(session: &Path, config: &crate::config::Config) -> Result<Self> {
        Self::open_with_diagnostics(session, config, true)
    }
    fn open_with_diagnostics(session: &Path, config: &crate::config::Config, enabled: bool) -> Result<Self> {
        let dir = session.join("diagnostics");
        let file = if enabled {
            crate::workspace::private_dir(session)?;
            crate::workspace::private_dir(&dir)?;
            crate::workspace::private_dir(&dir.join("artifacts"))?;
            let file = OpenOptions::new()
                .create(true)
                .append(true)
                .mode(0o600)
                .open(dir.join("trace.jsonl"))?;
            Some(Mutex::new(file))
        } else { None };
        let trace = Self(Arc::new(Inner {
            dir,
            file,
            session: session.to_path_buf(),
            secrets: Mutex::new(vec![]),
            run: crate::protocol::id("run"),
            prefixes: Mutex::new(std::collections::HashMap::new()),
        }));
        if let Some(key) = &config.api_key {
            trace.secret(key);
        }
        for profile in &config.provider_profiles {
            if let Some(key) = &profile.api_key { trace.secret(key); }
        }
        for server in config.mcp_servers.values() {
            if let Some(key) = &server.bearer_token {
                trace.secret(key);
            }
            for (name, key) in server.headers.iter().chain(server.env.iter()) {
                let name = name.to_ascii_lowercase();
                if [
                    "key",
                    "token",
                    "secret",
                    "password",
                    "passwd",
                    "auth",
                    "credential",
                    "cookie",
                    "signature",
                ]
                .iter()
                .any(|part| name.contains(part))
                    || reqwest::Url::parse(key).is_ok_and(|url| url.password().is_some())
                {
                    trace.secret(key);
                }
            }
            if let Some(oauth) = &server.oauth
                && let Some(key) = &oauth.client_secret
            {
                trace.secret(key);
            }
        }
        for name in [
            "TEXO_AGENT_API_KEY",
            "OPENAI_API_KEY",
            "ANTHROPIC_API_KEY",
            "OPENCODE_API_KEY",
        ] {
            if let Ok(key) = std::env::var(name) {
                trace.secret(&key);
            }
        }
        trace.record("diagnostics_started",json!({"version":env!("CARGO_PKG_VERSION"),"build_sha":env!("TEXO_AGENT_BUILD_SHA"),"build_dirty":env!("TEXO_AGENT_BUILD_DIRTY"),"tool_schema_version":crate::tool_schema::VERSION,"pid":std::process::id(),"session":session,"log_directory":trace.0.dir}))?;
        Ok(trace)
    }
    pub fn enabled(&self) -> bool { self.0.file.is_some() }
    pub fn secret(&self, secret: &str) {
        if !secret.is_empty() {
            let mut keys = self.0.secrets.lock().unwrap();
            if !keys.iter().any(|s| s == secret) {
                keys.push(secret.into());
                if let Ok(escaped) = serde_json::to_string(secret) {
                    let escaped = &escaped[1..escaped.len() - 1];
                    if escaped != secret {
                        keys.push(escaped.into());
                    }
                }
                keys.sort_by_key(|s| std::cmp::Reverse(s.len()));
            }
        }
    }
    pub fn redaction_version(&self) -> [u8; 32] {
        use sha2::{Digest, Sha256};
        let mut hash = Sha256::new();
        for secret in self.0.secrets.lock().unwrap().iter() {
            hash.update(secret.len().to_le_bytes());
            hash.update(secret.as_bytes());
        }
        hash.finalize().into()
    }
    pub fn redact(&self, bytes: &[u8]) -> Vec<u8> {
        let mut result = bytes.to_vec();
        for key in self.0.secrets.lock().unwrap().iter() {
            let needle = key.as_bytes();
            let finder = memchr::memmem::Finder::new(needle);
            let mut next = vec![];
            let mut start = 0;
            while let Some(offset) = finder.find(&result[start..])
            {
                let at = start + offset;
                next.extend_from_slice(&result[start..at]);
                next.extend_from_slice(b"[REDACTED]");
                start = at + needle.len();
            }
            next.extend_from_slice(&result[start..]);
            result = next;
        }
        result
    }
    pub fn record(&self, kind: &str, mut data: Value) -> Result<()> {
        let Some(file) = &self.0.file else { return Ok(()); };
        if let Ok(purpose) = PURPOSE.try_with(|purpose| *purpose)
            && let Some(fields) = data.as_object_mut()
        {
            fields.insert("purpose".into(), purpose.into());
        }
        let value = json!({"timestamp_ms":now_ms(),"run_id":self.0.run,"kind":kind,"call_id":TOOL_ID.try_with(Clone::clone).ok(),"data":data});
        let mut bytes = serde_json::to_vec(&self.redact_json(value))?;
        bytes.push(b'\n');
        let mut file = file.lock().unwrap();
        file.write_all(&bytes)?;
        file.sync_data()?;
        Ok(())
    }
    pub fn redact_json(&self, value: Value) -> Value {
        match value {
            Value::String(text) => {
                Value::String(String::from_utf8_lossy(&self.redact(text.as_bytes())).into_owned())
            }
            Value::Array(values) => {
                Value::Array(values.into_iter().map(|v| self.redact_json(v)).collect())
            }
            Value::Object(values) => Value::Object(
                values
                    .into_iter()
                    .map(|(k, v)| (k, self.redact_json(v)))
                    .collect(),
            ),
            other => other,
        }
    }
    pub fn artifact(&self, name: &str, bytes: &[u8]) -> Result<String> {
        if !self.enabled() { return Ok(String::new()); }
        self.redacted_artifact(name, &self.redact(bytes))
    }
    fn redacted_artifact(&self, name: &str, bytes: &[u8]) -> Result<String> {
        if !self.enabled() { return Ok(String::new()); }
        let relative = format!("artifacts/{name}");
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(self.0.dir.join(&relative))?;
        file.write_all(bytes)?;
        file.sync_all()?;
        Ok(relative)
    }
    pub fn stream(&self, name: &str) -> Result<Sink> {
        let relative = format!("artifacts/{name}");
        let file = if self.enabled() { Some(self.create_stream_file(&self.0.dir.join(&relative))?) } else { None };
        Ok(self.sink(file, relative))
    }
    /// Command output is functional read_tool_output data, even in the public edition.
    pub fn command_stream(&self, name: &str) -> Result<Sink> {
        if self.enabled() { return self.stream(name); }
        let directory = self.0.session.join("tool-outputs/commands");
        crate::workspace::private_dir(&directory)?;
        let file = self.create_stream_file(&directory.join(name))?;
        Ok(self.sink(Some(file), format!("tool-outputs/commands/{name}")))
    }
    fn create_stream_file(&self, path: &Path) -> Result<File> {
        Ok(OpenOptions::new().create_new(true).write(true).mode(0o600).open(path)?)
    }
    fn sink(&self, file: Option<File>, relative: String) -> Sink {
        Sink { trace: self.clone(), file, relative, tail: vec![], bytes: 0, finished: false }
    }
    pub fn exchange(&self, url: &str, body: &Value, key: &str, attempt: usize) -> Result<Exchange> {
        anyhow::ensure!(self.enabled(), "Agent diagnostic recording is disabled");
        self.secret(key);
        let id = crate::protocol::id("request");
        let scope = format!("{}:{}", PURPOSE.try_with(|p|*p).unwrap_or("main"), url);
        let current = RequestPrefix::new(&id, body);
        let comparison = {
            let mut prefixes = self.0.prefixes.lock().unwrap();
            let comparison = prefixes.get(&scope).map(|p|current.compare(p));
            prefixes.insert(scope, current);
            comparison
        };
        self.record("model_request_prefix", json!({"request_id":id,"wire_model":body["model"],
            "tool_schema_sha256":crate::tools::text_hash(&body.get("tools").unwrap_or(&Value::Null).to_string()),
            "comparison":comparison}))?;
        // Redact before content addressing; never write unredacted objects.
        let stored = crate::request_store::pack(&self.0.dir, self.redact_json(body.clone()))?;
        let request = self.redacted_artifact(
            &format!("{id}-request.json"),
            &serde_json::to_vec(&stored)?,
        )?;
        let sink = self.stream(&format!("{id}-response.txt"))?;
        self.record("model_request",json!({"request_id":id,"url":url,"model":body["model"],"attempt":attempt+1,"request":request,"response":sink.relative,"tool_schema_version":crate::tool_schema::VERSION,
            "tool_schema_sha256":crate::tools::text_hash(&body.get("tools").unwrap_or(&Value::Null).to_string()),
            "reasoning_wire":{"reasoning_effort":body["reasoning_effort"],"reasoning":body["reasoning"],"thinking":body["thinking"],"output_config":body["output_config"]}}))?;
        Ok(Exchange {
            trace: self.clone(),
            id,
            sink,
            started: Instant::now(),
            first_chunk_ms: None,
            last_chunk_ms: None,
            finished: false,
        })
    }
}
pub fn context() -> Option<Trace> { CURRENT.try_with(Clone::clone).ok() }
pub fn current() -> Option<Trace> { context().filter(Trace::enabled) }
pub struct Sink {
    trace: Trace,
    file: Option<File>,
    pub relative: String,
    tail: Vec<u8>,
    bytes: usize,
    finished: bool,
}
impl Sink {
    /// Complete structured observations can be redacted independently of the raw
    /// stream's retained suffix. Never flush that suffix early to deliver events.
    pub fn redact_json(&self, value: Value) -> Value { self.trace.redact_json(value) }
    pub fn write(&mut self, bytes: &[u8]) -> Result<()> {
        let Some(file) = &mut self.file else { return Ok(()); };
        self.bytes += bytes.len();
        self.tail.extend_from_slice(bytes);
        // Retain enough raw bytes that a credential split across network/pipe chunks
        // cannot leak. Redact only complete matches before deciding what can be flushed.
        self.tail = self.trace.redact(&self.tail);
        let hold = self
            .trace
            .0
            .secrets
            .lock()
            .unwrap()
            .iter()
            .map(|s| s.len())
            .max()
            .unwrap_or(1);
        if self.tail.len() > hold {
            let end = self.tail.len() - hold;
            file.write_all(&self.tail[..end])?;
            self.tail.drain(..end);
        }
        Ok(())
    }
    pub fn finish(&mut self) -> Result<()> {
        if !self.finished {
            if let Some(file) = &mut self.file {
                file.write_all(&self.trace.redact(&self.tail))?;
                file.sync_all()?;
            }
            self.tail.clear();
            self.finished = true;
        }
        Ok(())
    }
}
impl Drop for Sink {
    fn drop(&mut self) {
        let _ = self.finish();
    }
}
pub struct Exchange {
    trace: Trace,
    id: String,
    sink: Sink,
    started: Instant,
    first_chunk_ms: Option<u128>,
    last_chunk_ms: Option<u128>,
    finished: bool,
}
impl Exchange {
    pub fn id(&self) -> &str {
        &self.id
    }
    pub fn timeouts(&self, policy: Value) -> Result<()> {
        self.trace.record(
            "model_request_timeouts",
            json!({"request_id":self.id,"policy":policy}),
        )
    }
    pub fn request_progress(&self, phases: Value) -> Result<()> {
        self.trace.record("model_request_progress", json!({"request_id":self.id,"phases":phases}))
    }
    pub fn response(&self, response: &reqwest::Response) -> Result<()> {
        let headers = response.headers();
        let mut selected = serde_json::Map::new();
        for name in [
            "content-type",
            "retry-after",
            "x-request-id",
            "request-id",
            "x-opencode-request-id",
        ] {
            if let Some(v) = headers.get(name).and_then(|v| v.to_str().ok()) {
                selected.insert(name.into(), json!(v));
            }
        }
        self.trace.record("model_response_headers",json!({"request_id":self.id,"status":response.status().as_u16(),"headers":selected,"elapsed_ms":self.started.elapsed().as_millis()}))
    }
    pub fn usage(&self, event: &Value) -> Result<()> {
        for (location, usage) in [("usage", &event["usage"]), ("message.usage", &event["message"]["usage"]),
            ("response.usage", &event["response"]["usage"])] {
            if usage.is_object() {
                self.trace.record("model_raw_usage", json!({"request_id":self.id,"event_type":event["type"],
                    "location":location,"usage":usage}))?;
            }
        }
        Ok(())
    }
    pub fn chunk(&mut self, bytes: &[u8]) -> Result<()> {
        if !bytes.is_empty() {
            let elapsed = self.started.elapsed().as_millis();
            self.first_chunk_ms.get_or_insert(elapsed);
            self.last_chunk_ms = Some(elapsed);
        }
        self.sink.write(bytes)
    }
    pub fn finish(&mut self, outcome: &str) -> Result<()> {
        if !self.finished {
            self.sink.finish()?;
            self.trace.record("model_request_finished",json!({"request_id":self.id,"outcome":outcome,"elapsed_ms":self.started.elapsed().as_millis(),"first_chunk_ms":self.first_chunk_ms,"last_chunk_ms":self.last_chunk_ms,"response_bytes":self.sink.bytes,"response":self.sink.relative}))?;
            for prefix in self.trace.0.prefixes.lock().unwrap().values_mut() {
                if prefix.id == self.id { prefix.finished = Some(Instant::now()); }
            }
            self.finished = true;
        }
        Ok(())
    }
}
impl Drop for Exchange {
    fn drop(&mut self) {
        let _ = self.finish("interrupted_or_error");
    }
}

/// Export a stable copy into a NEW directory. Never include credentials/config or worker specs.
pub fn export(session: &Path, output: &Path, config: &crate::config::Config) -> Result<()> {
    crate::edition::require_diagnostics()?;
    export_internal(session, output, config)
}
fn export_internal(session: &Path, output: &Path, config: &crate::config::Config) -> Result<()> {
    if !session.is_dir() {
        bail!("Session directory does not exist: {}", session.display());
    }
    let resolved_output = output
        .parent()
        .context("Missing export parent")?
        .canonicalize()?
        .join(output.file_name().context("Missing export name")?);
    if resolved_output.starts_with(session.canonicalize()?) {
        bail!("Export directory must be outside the session directory");
    }
    std::fs::create_dir(output).context("Export directory must not already exist")?;
    std::fs::set_permissions(output, std::fs::Permissions::from_mode(0o700))?;
    let redactor = Trace::open_with_diagnostics(&output.join(".redaction"), config, true)?;
    fn copy(source: &Path, dest: &Path, redactor: &Trace) -> Result<()> {
        if !source.exists() {
            return Ok(());
        }
        if std::fs::symlink_metadata(source)?.file_type().is_symlink() {
            bail!("Diagnostic export refuses symlinks");
        }
        if source.is_dir() {
            crate::workspace::private_dir(dest)?;
            for item in std::fs::read_dir(source)? {
                let item = item?;
                if source.file_name().is_some_and(|n| n == "diagnostics") && item.file_name() == "request-objects" { continue; }
                copy(&item.path(), &dest.join(item.file_name()), redactor)?;
            }
            return Ok(());
        }
        // Redact JSON string values without changing numeric fields or object keys.
        // Old recordings may contain credentials, so the export still applies its own pass.
        if source.extension().is_some_and(|e| e == "json")
            && let Ok(value) = serde_json::from_reader::<_, Value>(File::open(source)?)
        {
            let mut file = OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o600)
                .open(dest)?;
            let value = if source.file_name().is_some_and(|n| n == "texo-agent-state.json") {
                crate::snapshot::load(source)?
            } else if source.file_name().is_some_and(|n| n.to_string_lossy().ends_with("-request.json")) {
                crate::request_store::unpack(source.parent().and_then(Path::parent).context("Missing diagnostics directory")?, value)?
            } else { value };
            crate::json_io::write(&mut file, &redactor.redact_json(value))?;
            file.sync_all()?;
            return Ok(());
        }
        if source.extension().is_some_and(|e| e == "jsonl") {
            use std::io::BufRead;
            let mut reader = std::io::BufReader::new(File::open(source)?);
            let mut file = OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o600)
                .open(dest)?;
            let mut line = vec![];
            while reader.read_until(b'\n', &mut line)? != 0 {
                if let Ok(value) = serde_json::from_slice::<Value>(&line) {
                    crate::json_io::write(&mut file, &redactor.redact_json(value))?;
                    if line.ends_with(b"\n") {
                        file.write_all(b"\n")?;
                    }
                } else {
                    file.write_all(&redactor.redact(&line))?;
                }
                line.clear();
            }
            file.sync_all()?;
            return Ok(());
        }
        // Streaming, secret-aware export also handles recordings made before this run.
        let mut reader = File::open(source)?;
        let file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(dest)?;
        let mut sink = Sink {
            trace: redactor.clone(),
            file: Some(file),
            relative: String::new(),
            tail: vec![],
            bytes: 0,
            finished: false,
        };
        let mut buf = [0; 65536];
        loop {
            let n = reader.read(&mut buf)?;
            if n == 0 {
                break;
            }
            sink.write(&buf[..n])?;
        }
        sink.finish()
    }
    fn session_copy(source: &Path, dest: &Path, redactor: &Trace) -> Result<()> {
        crate::workspace::private_dir(dest)?;
        for name in ["events.jsonl", "texo-agent-state.json", "diagnostics"] {
            copy(&source.join(name), &dest.join(name), redactor)?;
        }
        Ok(())
    }
    session_copy(session, output, &redactor)?;
    if session.join("tasks").is_dir() {
        crate::workspace::private_dir(&output.join("workers"))?;
        for item in std::fs::read_dir(session.join("tasks"))? {
            let item = item?;
            if !item.file_type()?.is_dir() {
                continue;
            }
            let dest = output.join("workers").join(item.file_name());
            session_copy(&item.path().join("sessions/worker"), &dest, &redactor)?;
            let supervisor = item.path().join("supervisor");
            if supervisor.exists() {
                session_copy(
                    &supervisor,
                    &output
                        .join("workers")
                        .join(format!("{}-supervisor", item.file_name().to_string_lossy())),
                    &redactor,
                )?;
            }
            for name in [
                "status.json",
                "events.jsonl",
                "controls.jsonl",
                "worker.log",
            ] {
                if !dest.join(name).exists() {
                    copy(&item.path().join(name), &dest.join(name), &redactor)?;
                }
            }
        }
    }
    drop(redactor);
    std::fs::remove_dir_all(output.join(".redaction"))?;
    crate::log_view::write(output)?;
    Ok(())
}

pub fn rpc(kind: &str, value: &Value) -> Result<()> {
    if let Some(trace) = current() {
        trace.record(kind, value.clone())?;
    }
    Ok(())
}
pub fn stderr(
    mut stream: tokio::process::ChildStderr,
    source: &str,
) -> Result<tokio::task::JoinHandle<()>> {
    use tokio::io::AsyncReadExt;
    let trace = current();
    let id = crate::protocol::id(source);
    let mut sink = trace
        .as_ref()
        .map(|t| t.stream(&format!("{id}-stderr.txt")))
        .transpose()?;
    if let Some(trace) = &trace {
        trace.record(
            "server_stderr",
            json!({"server_id":id,"source":source,"stderr":sink.as_ref().map(|s|&s.relative)}),
        )?;
    }
    let task = tokio::spawn(async move {
        let result = async {
            let mut buf = [0; 8192];
            loop {
                let n = stream.read(&mut buf).await?;
                if n == 0 {
                    break;
                }
                if let Some(log) = &mut sink {
                    log.write(&buf[..n])?;
                }
            }
            if let Some(log) = &mut sink {
                log.finish()?;
            }
            Ok::<(), anyhow::Error>(())
        }
        .await;
        if let Err(error) = result
            && let Some(trace) = &trace
        {
            let _ = trace.record(
                "diagnostics_error",
                json!({"server_id":id,"message":error.to_string()}),
            );
        }
    });
    Ok(task)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn public_build_does_not_create_diagnostics() {
        if crate::edition::diagnostics_enabled() { return; }
        let temp = tempfile::tempdir().unwrap();
        let trace = Trace::open(temp.path(), &crate::config::Config::default()).unwrap();
        trace.record("event", json!({"text":"conversation"})).unwrap();
        trace.artifact("response.txt", b"response").unwrap();
        let mut sink = trace.stream("response-stream.txt").unwrap();
        sink.write(b"response").unwrap();
        sink.finish().unwrap();
        assert!(!temp.path().join("diagnostics").exists());
    }

    #[tokio::test]
    async fn both_editions_preserve_readable_command_outputs_without_public_diagnostics() {
        for enabled in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let trace = Trace::open_with_diagnostics(temp.path(), &crate::config::Config::default(), enabled).unwrap();
            trace.secret("private-fixture-token");
            let result = CURRENT.scope(trace.clone(), crate::tools::shell(temp.path(), "printf private-fixture-token", 5)).await.unwrap();
            assert_eq!(result["exit_code"], 0);
            let id = result["stdout_output"]["output_id"].as_str().unwrap();
            let output = crate::context_cleanup::read(temp.path(), &json!({"output_id":id})).unwrap();
            assert_eq!(output["text"], "[REDACTED]");
            assert_eq!(temp.path().join("diagnostics").exists(), enabled);
            let mut sink = trace.stream("unneeded-stderr.txt").unwrap();
            sink.write(b"server noise").unwrap();
            sink.finish().unwrap();
            trace.artifact("request.json", b"model input").unwrap();
            assert_eq!(temp.path().join("diagnostics/artifacts/request.json").exists(), enabled);
            if !enabled {
                assert!(temp.path().join("tool-outputs/commands").is_dir());
                assert!(trace.exchange("https://invalid.example", &json!({}), "", 0).is_err());
                assert!(CURRENT.scope(trace, async { current() }).await.is_none());
                assert!(!temp.path().join("diagnostics").exists());
            }
        }
    }
    #[test]
    fn internal_build_records_requests_and_responses() {
        let temp = tempfile::tempdir().unwrap();
        let trace = Trace::open_internal(temp.path(), &crate::config::Config::default()).unwrap();
        let mut exchange = trace.exchange("https://invalid.example", &json!({"messages":[], "model":"fixture"}), "fixture-token", 0).unwrap();
        exchange.chunk(b"model response").unwrap();
        exchange.finish("ok").unwrap();
        let response = std::fs::read_to_string(temp.path().join("diagnostics").join(&exchange.sink.relative)).unwrap();
        assert_eq!(response, "model response");
        assert!(temp.path().join("diagnostics/trace.jsonl").is_file());
    }
    #[test]
    fn byte_search_keeps_binary_bytes_and_longest_nonoverlapping_secret_rules() {
        let temp = tempfile::tempdir().unwrap();
        let trace = Trace::open_internal(temp.path(), &crate::config::Config::default()).unwrap();
        trace.secret("abab");
        trace.secret("ab");
        trace.secret("中文\n\"");
        let mut input = vec![0xff];
        input.extend_from_slice(b"ababab:");
        input.extend_from_slice("中文\n\"".as_bytes());
        input.extend_from_slice(b":unchanged\0");
        let mut expected = vec![0xff];
        expected.extend_from_slice(b"[REDACTED][REDACTED]:[REDACTED]:unchanged\0");
        assert_eq!(trace.redact(&input), expected);
        assert_eq!(trace.redact(b"normal output with no credentials"), b"normal output with no credentials");
        assert_eq!(trace.redact(b""), b"");
    }

    #[test]
    fn export_materializes_deduplicated_requests_and_redacts_before_and_after_storage() {
        let temp = tempfile::tempdir().unwrap(); let session=temp.path().join("session");
        let config=crate::config::Config { api_key:Some("secret-at-record".into()), ..Default::default() };
        let trace=Trace::open_internal(&session, &config).unwrap();
        let body=json!({"model":"fixture","messages":[{"role":"user","content":"source ".repeat(5000) + "secret-at-record secret-at-export"}]});
        let mut log=trace.exchange("https://example.test/v1", &body, "secret-at-record",0).unwrap(); log.finish("completed").unwrap();
        let rows=std::fs::read_to_string(session.join("diagnostics/trace.jsonl")).unwrap();
        let row=rows.lines().map(|l|serde_json::from_str::<Value>(l).unwrap()).find(|v|v["kind"]=="model_request").unwrap();
        let relative=row["data"]["request"].as_str().unwrap();
        let manifest=std::fs::read_to_string(session.join("diagnostics").join(relative)).unwrap();
        assert!(manifest.len()<1024 && manifest.contains("ctx_request_storage"));
        for item in std::fs::read_dir(session.join("diagnostics/request-objects")).unwrap() {
            assert!(!std::fs::read_to_string(item.unwrap().path()).unwrap().contains("secret-at-record"));
        }
        let config=crate::config::Config { api_key:Some("secret-at-export".into()), ..Default::default() };
        let output=temp.path().join("export");export_internal(&session,&output,&config).unwrap();
        let restored:Value=serde_json::from_reader(File::open(output.join("diagnostics").join(relative)).unwrap()).unwrap();
        assert!(restored.get("messages").is_some() && restored.get("ctx_request_storage").is_none());
        assert!(!restored.to_string().contains("secret-at-export"));
        assert!(!output.join("diagnostics/request-objects").exists());
    }
    #[test]
    fn prefix_comparison_distinguishes_append_tool_change_and_history_rewrite() {
        let body = json!({"model":"fixture","tools":[{"name":"read"}],"messages":[{"role":"user","content":"first"}]});
        let before = RequestPrefix::new("first", &body);
        let mut appended = body.clone();
        appended["messages"].as_array_mut().unwrap().push(json!({"role":"assistant","content":"reply"}));
        let comparison = RequestPrefix::new("second", &appended).compare(&before);
        assert_eq!(comparison["previous_messages_preserved"], true);
        assert_eq!(comparison["changed_request_fields"], json!([]));
        appended["tools"] = json!([]);
        assert_eq!(RequestPrefix::new("third", &appended).compare(&before)["changed_request_fields"], json!(["tools"]));
        appended["messages"][0]["content"] = "rewritten".into();
        assert_eq!(RequestPrefix::new("fourth", &appended).compare(&before)["first_different_message"], 0);
        assert!(!serde_json::to_string(&comparison).unwrap().contains("reply"));
    }
    #[test]
    fn public_mcp_parameters_and_json_structure_survive_redaction_and_export() {
        let temp = tempfile::tempdir().unwrap();
        let mut config = crate::config::Config::default();
        config.mcp_servers.insert(
            "fixture".into(),
            crate::config::McpConfig {
                env: [
                    ("DEBUG".into(), "1".into()),
                    ("API_TOKEN".into(), "private-token".into()),
                ]
                .into(),
                headers: [("Content-Type".into(), "application/json".into())].into(),
                ..Default::default()
            },
        );
        let session = temp.path().join("session");
        let trace = Trace::open_internal(&session, &config).unwrap();
        let value = trace
            .redact_json(json!({"number":1,"mime":"application/json","token":"private-token"}));
        assert_eq!(
            value,
            json!({"number":1,"mime":"application/json","token":"[REDACTED]"})
        );
        trace.secret("1");
        trace
            .record("event", json!({"seq":1,"1":"1","enabled":true}))
            .unwrap();
        let raw = std::fs::read_to_string(session.join("diagnostics/trace.jsonl")).unwrap();
        let row: Value = serde_json::from_str(raw.lines().last().unwrap()).unwrap();
        assert_eq!(
            row["data"],
            json!({"seq":1,"1":"[REDACTED]","enabled":true})
        );
        config.api_key = Some("1".into());
        let output = temp.path().join("export");
        export_internal(&session, &output, &config).unwrap();
        let exported = std::fs::read_to_string(output.join("diagnostics/trace.jsonl")).unwrap();
        for line in exported.lines() {
            serde_json::from_str::<Value>(line).unwrap();
        }
        let last: Value = serde_json::from_str(exported.lines().last().unwrap()).unwrap();
        assert_eq!(last["data"]["seq"], 1);
        assert!(last["data"].get("1").is_some());
    }
    #[test]
    fn credentials_are_redacted_at_every_pipe_boundary_and_json_escape() {
        let temp = tempfile::tempdir().unwrap();
        let secret = "s3cr\"et-token";
        let config = crate::config::Config {
            api_key: Some(secret.into()),
            ..Default::default()
        };
        let trace = Trace::open_internal(temp.path(), &config).unwrap();
        let input = format!("before {secret} after");
        for cut in 0..=input.len() {
            let mut sink = trace.stream(&format!("test-{cut}.txt")).unwrap();
            sink.write(&input.as_bytes()[..cut]).unwrap();
            sink.write(&input.as_bytes()[cut..]).unwrap();
            sink.finish().unwrap();
            assert_eq!(
                std::fs::read_to_string(trace.0.dir.join(&sink.relative)).unwrap(),
                "before [REDACTED] after"
            );
        }
        let bytes = trace.redact(&serde_json::to_vec(&json!({"echo":secret})).unwrap());
        assert_eq!(
            serde_json::from_slice::<Value>(&bytes).unwrap()["echo"],
            "[REDACTED]"
        );
    }
}
