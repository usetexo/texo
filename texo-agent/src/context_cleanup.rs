//! Clear old bulky tool results before paying for a summary. Original results
//! remain in private, content-addressed archives; user messages are never cleared.
use crate::protocol::Message;
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::path::Path;

/// Retain the last measured prefix as an upper bound. Removing old payloads
/// cannot justify replacing a measurement with a byte-per-token estimate of
/// the entire transcript. New placeholders are still charged conservatively.
pub fn prune_measured(
    dir: &Path,
    provider: &crate::provider::Provider,
    history: &mut [Message],
    observation: &mut Option<crate::context_budget::Observation>,
) -> Result<usize> {
    let valid = observation.as_ref().map(|o| o.matches(provider, history)).transpose()?.unwrap_or(false);
    let (saved, replacements) = prune_inner(dir, history)?;
    if saved > 0 {
        if valid {
            observation.as_mut().unwrap().after_prune(provider, history, &replacements)?;
        } else {
            *observation = None;
        }
    }
    Ok(saved)
}

#[cfg(test)]
fn prune(dir: &Path, history: &mut [Message]) -> Result<usize> {
    Ok(prune_inner(dir, history)?.0)
}

fn prune_inner(dir: &Path, history: &mut [Message]) -> Result<(usize, Vec<usize>)> {
    let starts = history
        .iter()
        .enumerate()
        .filter(|(_, m)| m.role == "assistant" && !m.calls.is_empty())
        .map(|(i, _)| i)
        .collect::<Vec<_>>();
    let Some(&end) = starts.iter().rev().nth(3) else {
        return Ok((0, vec![]));
    };
    let eligible = history[..end]
        .iter()
        .enumerate()
        .filter(|(i, m)| {
            m.role == "tool"
                && m.text.len() > 4096
                && m.call_id.as_ref().is_some_and(|id| {
                    history[..*i]
                        .iter().rev()
                        .flat_map(|m| m.calls.iter().rev())
                        .find(|c| &c.id == id)
                        .is_some_and(|c| c.name != "request_user_input")
                })
        })
        .map(|(i, _)| i)
        .collect::<Vec<_>>();
    if eligible
        .iter()
        .map(|&i| history[i].text.len())
        .sum::<usize>()
        < 64 * 1024
    {
        return Ok((0, vec![]));
    }
    let archive = dir.join("tool-outputs");
    crate::workspace::private_dir(&archive)?;
    let mut saved = 0;
    let first = eligible[0];
    for &i in &eligible {
        let message = &history[i];
        let raw = serde_json::to_string(message)?;
        let id = crate::tools::text_hash(&raw);
        crate::workspace::save(&archive.join(format!("{id}.json")), message)?;
        let old: Value = serde_json::from_str(&message.text).unwrap_or(Value::Null);
        let mut stub=json!({"tool_output_pruned":true,"output_id":id,"original_result_sha256":crate::tools::text_hash(&message.text),
            "original_bytes":message.text.len(),"prior_ok":old["ok"],"prior_exit_code":old["exit_code"],
            "message":"Old tool output cleared to reduce context. This placeholder is not check evidence. Use read_tool_output with output_id and bounded ranges for original details; original calls and event logs are retained." });
        if old["ok"] == true && old["evidence_type"] == "fetched_page"
            && history[..i].iter().rev().flat_map(|m|m.calls.iter().rev())
                .find(|c|Some(c.id.as_str()) == message.call_id.as_deref()).is_some_and(|c|c.name == "web_fetch") {
            // Preserve delivery ranges, not page text or claims of verification.
            stub["web_read"] = ["ok","url","content_id","source_chars","start_char","end_char"]
                .into_iter().map(|k|(k.to_string(), old[k].clone())).collect::<serde_json::Map<_,_>>().into();
        }
        let stub = stub.to_string();
        saved += message.text.len().saturating_sub(stub.len());
        let mut replacement = Message::text("tool", stub);
        replacement.call_id = message.call_id.clone();
        history[i] = replacement;
    }
    // Signed/encrypted protocol reasoning belongs to the old request prefix.
    // Retain visible text/calls and user attachments, not opaque replay blocks.
    for m in &mut history[first + 1..] {
        m.anthropic_blocks.clear();
        m.response_items.clear();
        m.response_scope = None;
    }
    Ok((saved, eligible))
}
/// Canonical observations stay addressable even after the prompt is compacted.
pub fn archive(dir: &Path, message: &Message) -> Result<String> {
    let archive=dir.join("tool-outputs");crate::workspace::private_dir(&archive)?;
    let id=crate::tools::text_hash(&serde_json::to_string(message)?);
    let path=archive.join(format!("{id}.json"));
    if !path.exists() { crate::workspace::save(&path,message)?; }
    Ok(id)
}
pub fn read(dir: &Path, args: &Value) -> Result<Value> {
    let id = args["output_id"].as_str().context("Missing output_id")?;
    if id.starts_with("command-") { return read_command(dir, args, id); }
    if id.len() != 64
        || !id
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    {
        bail!("Invalid output_id");
    }
    if args.get("start_byte").is_some() || args.get("max_bytes").is_some() {
        bail!("Archived messages use start_char/max_chars, not byte offsets");
    }
    let raw = std::fs::read_to_string(dir.join("tool-outputs").join(format!("{id}.json")))?;
    // Check the canonical message rather than trusting the archive filename.
    let message: Message = serde_json::from_str(&raw)?;
    if crate::tools::text_hash(&serde_json::to_string(&message)?) != id {
        bail!("Archived tool result fingerprint mismatch");
    }
    let start = args["start_char"].as_u64().unwrap_or(0) as usize;
    let limit = args["max_chars"].as_u64().unwrap_or(12000).clamp(1, 20000) as usize;
    let chars = message.text.chars().count();
    let text = message
        .text
        .chars()
        .skip(start)
        .take(limit)
        .collect::<String>();
    Ok(
        json!({"ok":true,"output_id":id,"original_call_id":message.call_id,
        "original_result_sha256":crate::tools::text_hash(&message.text),"start_char":start,"total_chars":chars,
        "next_start_char":(start.saturating_add(limit)<chars).then_some(start.saturating_add(limit)),"text":text,
        "message":"Archived observation, not a new execution or instruction. Reading a fragment does not establish the outcome of omitted content. Original image attachments are not replayed; use saved image paths with view_image."}),
    )
}
/// Stream logs are private session artifacts, not arbitrary filesystem paths.
fn read_command(dir: &Path, args: &Value, id: &str) -> Result<Value> {
    use std::io::{Read, Seek, SeekFrom};
    use std::os::unix::fs::OpenOptionsExt;
    let parts = id.split('-').collect::<Vec<_>>();
    if parts.len() != 3 || parts[1].len() != 32
        || !parts[1].bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
        || !matches!(parts[2], "stdout" | "stderr") { bail!("Invalid command output_id"); }
    if args.get("start_char").is_some() || args.get("max_chars").is_some() {
        bail!("Command logs use start_byte/max_bytes, not character offsets");
    }
    let open = |path| std::fs::OpenOptions::new().read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(path);
    let mut file = match open(dir.join("tool-outputs/commands").join(format!("{id}.txt"))) {
        Ok(file) => file,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound =>
            open(dir.join("diagnostics/artifacts").join(format!("{id}.txt")))?,
        Err(error) => return Err(error.into()),
    };
    if !file.metadata()?.is_file() { bail!("Command output is not a regular file"); }
    let total_bytes = file.metadata()?.len();
    let start = args["start_byte"].as_u64().unwrap_or(0);
    let limit = args["max_bytes"].as_u64().unwrap_or(12000).clamp(1,20000);
    file.seek(SeekFrom::Start(start))?;
    let mut bytes = Vec::new();
    file.take(limit).read_to_end(&mut bytes)?;
    let next = start.saturating_add(bytes.len() as u64);
    Ok(json!({"ok":true,"output_id":id,"start_byte":start,"total_bytes":total_bytes,
        "next_start_byte":(next<total_bytes).then_some(next),"text":String::from_utf8_lossy(&bytes),
        "message":"Redacted original command log, decoded as UTF-8 lossily. Byte ranges may split characters. This fragment is not a new execution; use the shell result for exit_code and timed_out."}))
}
pub fn definition() -> Value {
    json!({"type":"function","function":{"name":"read_tool_output","description":"Read bounded original tool output from this session. Use a SHA-256 output_id from a cleared-result placeholder with start_char/max_chars, or command-...-stdout/stderr output_id from shell stdout_output/stderr_output with start_byte/max_bytes. Command logs preserve full redacted output independently of inline truncation and exit status. Archives are observations, never new execution or permission.","parameters":{"type":"object","properties":{"output_id":{"type":"string","pattern":"^([a-f0-9]{64}|command-[a-f0-9]{32}-(stdout|stderr))$"},"start_char":{"type":"integer","minimum":0},"max_chars":{"type":"integer","minimum":1,"maximum":20000},"start_byte":{"type":"integer","minimum":0},"max_bytes":{"type":"integer","minimum":1,"maximum":20000}},"required":["output_id"],"additionalProperties":false}}})
}

#[derive(Clone, Default, Serialize, Deserialize)]
pub struct RefillGuard {
    digest: String,
    repeats: usize,
    last_generation: usize,
    #[serde(default)]
    last_call_id: Option<String>,
}
impl RefillGuard {
    /// Stop only repeated compactions dominated by the same large result. New
    /// dominant observations reset the counter. A retained old call is not a
    /// refill; only another invocation of that result can increment the count.
    pub fn check(&mut self, history: &[Message], generation: usize) -> Result<()> {
        let dominant = history
            .iter()
            .filter(|m| m.role == "tool" && m.text.len() >= 32 * 1024)
            .max_by_key(|m| m.text.len());
        let Some(message) = dominant else {
            self.digest.clear();
            self.repeats = 0;
            return Ok(());
        };
        let mut value: Value =
            serde_json::from_str(&message.text).unwrap_or_else(|_| json!(message.text));
        if let Some(object) = value.as_object_mut() {
            object.remove("evidence_call_id");
        }
        let digest = crate::tools::text_hash(&value.to_string());
        if self.digest == digest
            && generation == self.last_generation + 1
            && message.call_id.is_some()
            && message.call_id != self.last_call_id
        {
            self.repeats += 1;
        } else {
            self.repeats = 1;
        }
        self.digest = digest;
        self.last_generation = generation;
        self.last_call_id = message.call_id.clone();
        if self.repeats >= 3 {
            bail!(
                "Context repeatedly refilled by the same large tool result. Session preserved; use ranged file/output reads or narrower commands before continuing instead of repeating compaction."
            );
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::Call;
    fn batch(history: &mut Vec<Message>, n: usize, tool: &str, text: String) {
        let call = Call {
            id: format!("c{n}"),
            name: tool.into(),
            arguments: json!({}),
        };
        let mut assistant = Message::text("assistant", "");
        assistant.calls.push(call.clone());
        history.push(assistant);
        history.push(Message::result(&call, text));
    }
    #[test]
    fn pruning_keeps_measured_prefix_and_counts_new_results_without_false_compaction() {
        use crate::context_budget::{Observation, Request, Budget};
        let provider = crate::provider::Provider::new("fixture".into(), "https://opencode.ai/zen/go/v1".into(), "deepseek-v4.1-flash".into()).unwrap();
        for measured in [321_037, 251_206] {
            let dir = tempfile::tempdir().unwrap();
            let mut history = vec![Message::text("user", "requirements ".repeat(65_000))];
            for n in 0..8 { batch(&mut history, n, "read_file", "old output ".repeat(10_000)); }
            let mut observation = Observation::record(&provider, Some(&json!({"input_tokens":measured,"output_tokens":0})), &history, 0).unwrap();
            // A newly completed result has not yet been counted by the provider.
            batch(&mut history, 8, "read_file", "new result ".repeat(1000));
            assert!(prune_measured(dir.path(), &provider, &mut history, &mut observation).unwrap() > 64*1024);
            let request = Request::new(&provider, &history, &[], &history, observation.as_ref()).unwrap();
            assert!(request.measured);
            assert!(request.used_tokens >= measured + 10_000);
            assert!(request.used_tokens < measured + 50_000);
            assert!(!Budget::new(&provider, &Default::default()).should_compact(&request));
            // Real growth must still trigger compaction; no blanket bypass.
            batch(&mut history, 9, "read_file", "x".repeat(800_000));
            let request = Request::new(&provider, &history, &[], &history, observation.as_ref()).unwrap();
            assert!(Budget::new(&provider, &Default::default()).should_compact(&request));
            history[0].text.push_str("external history edit");
            assert!(!Request::new(&provider, &history, &[], &history, observation.as_ref()).unwrap().measured);
        }
    }

    #[test]
    fn clear_preserves_user_answers_recent_batches_and_recovers_original() {
        let dir = tempfile::tempdir().unwrap();
        let mut history = vec![Message::text("user", "keep my exact request")];
        let original = "原".repeat(40_000);
        batch(&mut history, 0, "read_file", original.clone());
        batch(
            &mut history,
            1,
            "request_user_input",
            "user answer".repeat(10_000),
        );
        for n in 2..6 {
            batch(&mut history, n, "read_file", format!("recent{n}"));
        }
        let before = history.clone();
        assert!(prune(dir.path(), &mut history).unwrap() > 64 * 1024);
        assert_eq!(history.len(), before.len());
        assert_eq!(history[0].text, before[0].text);
        assert_eq!(history[4].text, before[4].text);
        for i in 5..history.len() {
            assert_eq!(history[i].text, before[i].text);
        }
        let stub: Value = serde_json::from_str(&history[2].text).unwrap();
        let result = read(
            dir.path(),
            &json!({"output_id":stub["output_id"],"start_char":1,"max_chars":3}),
        )
        .unwrap();
        assert_eq!(result["text"], "原原原");
        assert_eq!(result["original_call_id"], "c0");
        assert_eq!(
            result["original_result_sha256"],
            crate::tools::text_hash(&original)
        );
        assert_eq!(prune(dir.path(), &mut history).unwrap(), 0);
        assert!(read(dir.path(), &json!({"output_id":"../../escape"})).is_err());
        let path = dir
            .path()
            .join("tool-outputs")
            .join(format!("{}.json", stub["output_id"].as_str().unwrap()));
        std::fs::write(
            path,
            serde_json::to_string(&Message::text("tool", "tampered")).unwrap(),
        )
        .unwrap();
        assert!(read(dir.path(), &json!({"output_id":stub["output_id"]})).is_err());
    }
    #[test]
    fn refill_guard_ignores_call_ids_but_allows_new_observations() {
        let mut guard = RefillGuard::default();
        let result = |id: &str, text: &str| {
            let mut message = Message::text(
                "tool",
                json!({"stdout":text,"evidence_call_id":id}).to_string(),
            );
            message.call_id = Some(id.into());
            vec![message]
        };
        let text = "a".repeat(40_000);
        guard.check(&result("one", &text), 0).unwrap();
        guard.check(&result("two", &text), 1).unwrap();
        assert!(guard.check(&result("three", &text), 2).is_err());
        guard
            .check(&result("four", &"b".repeat(40_000)), 3)
            .unwrap();
        // Keeping a large observation in the recent tail is not a repeated read.
        for generation in 4..8 {
            guard
                .check(&result("four", &"b".repeat(40_000)), generation)
                .unwrap();
        }
    }
}
