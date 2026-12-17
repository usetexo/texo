use crate::{
    protocol::{Call, Message},
    provider::{Provider, Response, Sse},
};
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashSet};

fn body(provider: &Provider, history: &[Message], definitions: &[Value]) -> Value {
    let mut messages: Vec<Value> = vec![];
    let mut system: Vec<Value> = vec![];
    for message in history {
        if message.role == "system" {
            let mut block = json!({"type":"text","text":message.text});
            if message.cache_breakpoint {
                block["cache_control"] = json!({"type":"ephemeral"});
            }
            system.push(block);
            continue;
        }
        let cache_control = message
            .cache_breakpoint
            .then(|| json!({"type":"ephemeral"}));
        let mut content = vec![];
        let role = if message.role == "tool" {
            let mut block = json!({"type":"tool_result","tool_use_id":message.call_id,"content":message.text});
            if let Some(control) = &cache_control {
                block["cache_control"] = control.clone();
            }
            content.push(block);
            "user"
        } else if message.role == "assistant"
            && !message.anthropic_blocks.is_empty()
            && message
                .response_scope
                .as_ref()
                .is_some_and(|s| s == &format!("{}:{}", provider.base_url, provider.model_id()))
        {
            content = message.anthropic_blocks.clone();
            "assistant"
        } else {
            if !message.text.is_empty() {
                let mut block = json!({"type":"text","text":message.text});
                if let Some(control) = &cache_control {
                    block["cache_control"] = control.clone();
                }
                content.push(block);
            }
            for image in &message.images {
                content.push(json!({"type":"image","source":{"type":"base64","media_type":image.mime,"data":image.base64}}));
            }
            for document in &message.documents {
                content.push(json!({"type":"document","title":document.name,"source":{"type":"base64","media_type":document.mime,"data":document.base64}}));
            }
            for call in &message.calls {
                content.push(
                    json!({"type":"tool_use","id":call.id,"name":call.name,"input":call.arguments}),
                );
            }
            message.role.as_str()
        };
        if content.is_empty() {
            continue;
        }
        if let Some(previous) = messages.last_mut().filter(|m| m["role"] == role) {
            previous["content"].as_array_mut().unwrap().extend(content);
        } else {
            messages.push(json!({"role":role,"content":content}));
        }
    }
    // Explicit review breakpoints already use their own four-block budget.
    // For ordinary conversations, cache the stable system and the last two
    // user boundaries. Keeping the earlier boundary also handles tool batches
    // larger than the API's automatic 20-content-block lookup window.
    if !history.iter().any(|m|m.cache_breakpoint) {
        if let Some(block) = system.last_mut() {
            block["cache_control"] = json!({"type":"ephemeral"});
        }
        for message in messages.iter_mut().rev().filter(|m|m["role"] == "user").take(2) {
            if let Some(block) = message["content"].as_array_mut().and_then(|a|a.last_mut()) {
                block["cache_control"] = json!({"type":"ephemeral"});
            }
        }
    }
    let mut body = json!({"model":provider.model_id(),"system":system,"messages":messages,"max_tokens":8192,"stream":true});
    if !definitions.is_empty() {
        body["tools"] = definitions.iter().map(|t| json!({"name":t["function"]["name"],"description":t["function"]["description"],"input_schema":t["function"]["parameters"]})).collect();
    }
    provider.apply_request_options(&mut body, "max_tokens");
    provider.apply_thinking(&mut body, crate::config::ProviderKind::Anthropic);
    body
}
pub async fn respond(
    provider: &Provider,
    history: &[Message],
    definitions: &[Value],
    mut delta: impl FnMut(&str) -> Result<()>,
) -> Result<Response> {
    let body = body(provider, history, definitions);
    let (mut response, mut exchange) = provider.send("messages", &body, true).await?;
    let mut parser = Parser::default();
    let sse = response
        .headers()
        .get("content-type")
        .and_then(|h| h.to_str().ok())
        .is_some_and(|s| s.contains("text/event-stream"));
    let mut total = 0;
    if sse {
        let mut sse = Sse::default();
        while let Some(chunk) = response.chunk().await? {
            if let Some(log) = &mut exchange {
                log.chunk(&chunk)?;
            }
            total += chunk.len();
            if total > crate::provider::MAX_STREAM_BYTES {
                bail!("Anthropic stream exceeds 16 MiB wire limit");
            }
            for data in sse.feed(&chunk)? {
                let value = serde_json::from_str(&data)?;
                if let Some(log) = &exchange { log.usage(&value)?; }
                parser.event(value, &mut delta)?;
                response.event_received();
            }
            if parser.done {
                break;
            }
        }
    } else {
        let mut raw = vec![];
        while let Some(chunk) = response.chunk().await? {
            if let Some(log) = &mut exchange {
                log.chunk(&chunk)?;
            }
            raw.extend_from_slice(&chunk);
            if raw.len() > 4 * 1024 * 1024 {
                bail!("Anthropic response too large");
            }
        }
        let result: Value = serde_json::from_slice(&raw)?;
        if result["error"].is_object() { return Err(crate::provider::stream_error("Anthropic", &result["error"])); }
        if let Some(log) = &exchange { log.usage(&result)?; }
        for (index, block) in result["content"]
            .as_array()
            .context("Missing Anthropic content")?
            .iter()
            .enumerate()
        {
            parser.blocks.insert(index as u64, block.clone());
            if block["type"] == "thinking" {
                crate::progress::reasoning(
                    &index.to_string(),
                    block["thinking"].as_str().unwrap_or(""),
                )?;
            }
            if let Some(text) = block["text"].as_str() {
                delta(text)?;
            }
        }
        parser.reason = result["stop_reason"].as_str().map(str::to_owned);
        parser.usage = result["usage"].clone();
        parser.done = true;
    }
    let mut response = parser.finish()?;
    response.message.response_scope =
        Some(format!("{}:{}", provider.base_url, provider.model_id()));
    if let Some(log) = &mut exchange {
        log.finish("completed")?;
    }
    Ok(response)
}
#[derive(Default)]
struct Parser {
    blocks: BTreeMap<u64, Value>,
    open: HashSet<u64>,
    arguments: BTreeMap<u64, String>,
    reason: Option<String>,
    done: bool,
    usage: Value,
}
impl Parser {
    fn event(&mut self, event: Value, delta: &mut impl FnMut(&str) -> Result<()>) -> Result<()> {
        match event["type"].as_str() {
            Some("message_start") => self.usage = event["message"]["usage"].clone(),
            Some("content_block_start") => {
                let index = event["index"].as_u64().context("Missing block index")?;
                if index > 127 || self.blocks.contains_key(&index) {
                    bail!("Invalid content block index");
                }
                if event["content_block"]["type"] == "thinking" {
                    crate::progress::reasoning(
                        &index.to_string(),
                        event["content_block"]["thinking"].as_str().unwrap_or(""),
                    )?;
                }
                self.blocks.insert(index, event["content_block"].clone());
                self.open.insert(index);
            }
            Some("content_block_delta") => {
                let index = event["index"].as_u64().context("Missing block index")?;
                if !self.open.contains(&index) {
                    bail!("Delta outside open content block");
                }
                match event["delta"]["type"].as_str() {
                    Some("text_delta") => {
                        let text = event["delta"]["text"]
                            .as_str()
                            .context("Missing text delta")?;
                        let block = self.blocks.get_mut(&index).unwrap();
                        block["text"] =
                            format!("{}{text}", block["text"].as_str().unwrap_or("")).into();
                        delta(text)?;
                    }
                    Some("thinking_delta" | "signature_delta") => {
                        let field = if event["delta"]["type"] == "thinking_delta" {
                            "thinking"
                        } else {
                            "signature"
                        };
                        let part = event["delta"][field]
                            .as_str()
                            .context("Missing thinking/signature delta")?;
                        if field == "thinking" {
                            crate::progress::reasoning(&index.to_string(), part)?;
                        }
                        let block = self.blocks.get_mut(&index).unwrap();
                        block[field] =
                            format!("{}{part}", block[field].as_str().unwrap_or("")).into();
                    }
                    Some("input_json_delta") => {
                        crate::progress::phase("tool_arguments")?;
                        self.arguments.entry(index).or_default().push_str(
                            event["delta"]["partial_json"]
                                .as_str()
                                .context("Missing JSON delta")?,
                        );
                    }
                    _ => bail!("Unsupported Anthropic delta type"),
                }
            }
            Some("content_block_stop") => {
                let index = event["index"].as_u64().context("Missing block index")?;
                if !self.open.remove(&index) {
                    bail!("Unexpected block stop");
                }
            }
            Some("message_delta") => {
                self.reason = event["delta"]["stop_reason"].as_str().map(str::to_owned);
                if let Some(usage) = event["usage"].as_object() {
                    if !self.usage.is_object() {
                        self.usage = json!({});
                    }
                    for (key, value) in usage {
                        self.usage[key] = value.clone();
                    }
                }
            }
            Some("message_stop") => self.done = true,
            Some("ping") => {}
            Some("error") => {
                return Err(crate::provider::stream_error("Anthropic", &event["error"]));
            }
            _ => {}
        }
        Ok(())
    }
    fn finish(self) -> Result<Response> {
        let usage = self.usage.is_object().then(|| json!({"input_tokens":self.usage["input_tokens"],"output_tokens":self.usage["output_tokens"],"cached_input_tokens":self.usage["cache_read_input_tokens"],"cache_creation_input_tokens":self.usage["cache_creation_input_tokens"]}));
        // Check before decoding tool JSON: even valid calls in a truncated
        // batch must be discarded, and partial JSON is not a syntax failure.
        if self.done && self.reason.as_deref() == Some("max_tokens") {
            return Err(crate::provider::OutputLimit { usage }.into());
        }
        if !self.done || !self.open.is_empty() {
            bail!("Incomplete Anthropic stream; no tools executed");
        }
        let expected = if self.blocks.values().any(|block| block["type"] == "tool_use") {
            "tool_use"
        } else {
            "end_turn"
        };
        if self.reason.as_deref() != Some(expected) {
            bail!("Incomplete Anthropic response (stop_reason={:?})", self.reason);
        }
        let mut message = Message::text("assistant", "");
        let mut ids = HashSet::new();
        for (index, mut block) in self.blocks {
            match block["type"].as_str() {
                Some("text") => message.text.push_str(block["text"].as_str().unwrap_or("")),
                Some("tool_use") => {
                    let id = block["id"]
                        .as_str()
                        .filter(|s| !s.is_empty())
                        .context("Missing tool id")?
                        .to_owned();
                    if !ids.insert(id.clone()) {
                        bail!("Duplicate tool id");
                    }
                    let arguments = if let Some(raw) = self.arguments.get(&index) {
                        crate::provider::tool_arguments(raw, usage.clone())?
                    } else {
                        crate::provider::tool_argument_object(block["input"].clone(), usage.clone())?
                    };
                    block["input"] = arguments.clone();
                    message.calls.push(Call {
                        id,
                        name: block["name"].as_str().context("Missing tool name")?.into(),
                        arguments,
                    });
                }
                Some("thinking" | "redacted_thinking") => {}
                _ => bail!("Unsupported Anthropic content block"),
            }
            message.anthropic_blocks.push(block);
        }
        Ok(Response { message, usage })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::ProviderKind;

    fn provider() -> Provider {
        let mut p = Provider::new("key".into(), "https://opencode.ai/zen/go/v1".into(), "claude-haiku-5-5".into()).unwrap();
        p.kind = ProviderKind::OpencodeGo;
        p
    }

    #[test]
    fn ordinary_conversations_cache_system_and_previous_user_boundaries() {
        let history = vec![Message::text("system", "stable policy"),
            Message::text("user", "first request"),Message::text("assistant", "read result"),
            Message::text("user", "follow up")];
        let body = body(&provider(), &history, &[]);
        assert_eq!(body["system"][0]["cache_control"],json!({"type":"ephemeral"}));
        assert_eq!(body["messages"][0]["content"][0]["cache_control"],json!({"type":"ephemeral"}));
        assert_eq!(body["messages"][2]["content"][0]["cache_control"],json!({"type":"ephemeral"}));
        assert!(body["messages"][1]["content"][0].get("cache_control").is_none());
    }

    #[test]
    fn cache_breakpoints_mark_only_flagged_anthropic_prefixes() {
        let provider = provider();
        let policy = {
            let mut m = crate::protocol::Message::text("system", "POLICY");
            m.cache_breakpoint = true;
            m
        };
        let evidence = {
            let mut m = crate::protocol::Message::text("user", "{\"transcript\":[]}") ;
            m.cache_breakpoint = true;
            m
        };
        let instruction = crate::protocol::Message::text("user", "no");
        let body = body(
            &provider,
            &[policy, evidence, instruction],
            &[],
        );
        assert_eq!(
            body["system"][0]["cache_control"],
            json!({"type":"ephemeral"})
        );
        let messages = body["messages"].as_array().unwrap();
        // Adjacent user messages merge into one; cache_control applies per block,
        // so the instruction after the evidence stays outside the cached prefix.
        assert_eq!(
            messages[0]["content"][0]["cache_control"],
            json!({"type":"ephemeral"})
        );
        assert_eq!(messages[0]["content"][1]["text"], "no");
        assert!(messages[0]["content"][1].get("cache_control").is_none());
    }
}
