//! Stateless Responses API. Persist the complete output item sequence, including encrypted
//! reasoning, so tools and session replay never lose the model's protocol state.
use crate::{
    protocol::{Call, Message},
    provider::{Provider, Response, Sse},
};
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::collections::HashSet;

fn response_scope(provider: &Provider) -> String {
    use sha2::{Digest, Sha256};
    let route = format!("{}:{}", provider.base_url, provider.model_id());
    match &provider.account {
        Some(account) => format!("{route}:account-{:x}", Sha256::digest(account.profile_id.as_bytes())),
        None => route,
    }
}

fn body(provider: &Provider, history: &[Message], definitions: &[Value]) -> Value {
    let scope = response_scope(provider);
    let mut input = vec![];
    for message in history {
        if message.role == "tool" {
            input.push(json!({"type":"function_call_output","call_id":message.call_id,"output":message.text}));
        } else if message.role == "assistant"
            && !message.response_items.is_empty()
            && message
                .response_scope
                .as_ref()
                .map_or(provider.account.is_none(), |s| s == &scope)
        {
            input.extend(message.response_items.clone());
        } else {
            let mut content = vec![json!({"type":"input_text","text":message.text})];
            content.extend(message.images.iter().map(|a| json!({"type":"input_image","image_url":format!("data:{};base64,{}",a.mime,a.base64)})));
            content.extend(message.documents.iter().map(|a| json!({"type":"input_file","filename":a.name,"file_data":format!("data:{};base64,{}",a.mime,a.base64)})));
            if message.role == "assistant" {
                // Cross-provider history has no native output items. EasyInputMessage's
                // string form preserves it without mislabeling assistant text as input_text.
                input.push(json!({"role":"assistant","content":message.text}));
            } else {
                input.push(json!({"role":message.role,"content":content}));
            }
            for call in &message.calls {
                input.push(json!({"type":"function_call","call_id":call.id,"name":call.name,"arguments":call.arguments.to_string()}));
            }
        }
    }
    // Existing tool schemas intentionally have optional fields; strict=false preserves them.
    let tools = definitions.iter().map(|d| json!({"type":"function","name":d["function"]["name"],"description":d["function"]["description"],"parameters":d["function"]["parameters"],"strict":false})).collect::<Vec<_>>();
    let mut body = json!({"model":provider.model_id(),"input":input,"tools":tools,"stream":true,"store":false,"include":["reasoning.encrypted_content"]});
    provider.apply_request_options(&mut body, "max_output_tokens");
    provider.apply_thinking(&mut body, crate::config::ProviderKind::OpenaiResponses);
    body
}

pub async fn respond(
    provider: &Provider,
    history: &[Message],
    definitions: &[Value],
    mut delta: impl FnMut(&str) -> Result<()>,
) -> Result<Response> {
    let body = body(provider, history, definitions);
    let (mut response, mut exchange) = provider.send("responses", &body, false).await?;
    let sse = response
        .headers()
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.contains("text/event-stream"));
    let mut parser = Sse::default();
    let mut total = 0;
    let mut raw = vec![];
    let mut streamed = String::new();
    let mut completed = None;
    while let Some(bytes) = response.chunk().await? {
        if let Some(log) = &mut exchange {
            log.chunk(&bytes)?;
        }
        total += bytes.len();
        if total > crate::provider::MAX_STREAM_BYTES {
            bail!("Responses output exceeds 16 MiB");
        }
        if !sse {
            raw.extend(bytes);
            continue;
        }
        for data in parser.feed(&bytes)? {
            if data == "[DONE]" {
                continue;
            }
            let event: Value = serde_json::from_str(&data).context("Invalid Responses event")?;
            response.event_received();
            match event["type"].as_str() {
                Some("response.output_text.delta" | "response.refusal.delta") => {
                    let part = event["delta"].as_str().context("Missing text delta")?;
                    streamed.push_str(part);
                    delta(part)?;
                }
                Some("response.reasoning_summary_text.delta") => {
                    let block = format!(
                        "{}-{}",
                        event["item_id"].as_str().unwrap_or("reasoning"),
                        event["summary_index"].as_u64().unwrap_or(0)
                    );
                    crate::progress::reasoning(&block, event["delta"].as_str().unwrap_or(""))?;
                }
                Some("response.function_call_arguments.delta") => {
                    crate::progress::phase("tool_arguments")?;
                }
                Some("response.completed") => {
                    completed = Some(event["response"].clone());
                }
                Some("error" | "response.failed") => {
                    let error = if event["type"] == "response.failed" {
                        &event["response"]["error"]
                    } else if event["error"].is_object() {
                        &event["error"]
                    } else {
                        &event
                    };
                    return Err(crate::provider::stream_error("Responses", error));
                }
                Some("response.incomplete") => {
                    bail!("Responses stream was incomplete; no tools were executed")
                }
                _ => {}
            }
        }
        if completed.is_some() {
            break;
        }
    }
    let response = if sse {
        completed.context(
            "Incomplete Responses stream: missing response.completed; no tools were executed",
        )?
    } else {
        serde_json::from_slice(&raw).context("Invalid Responses JSON")?
    };
    if response["error"].is_object() { return Err(crate::provider::stream_error("Responses", &response["error"])); }
    if let Some(items) = response["output"].as_array() {
        for item in items.iter().filter(|item| item["type"] == "reasoning") {
            if let Some(parts) = item["summary"].as_array() {
                for (index, part) in parts.iter().enumerate() {
                    if part["type"] == "summary_text" {
                        let block =
                            format!("{}-{index}", item["id"].as_str().unwrap_or("reasoning"));
                        crate::progress::summary(&block, part["text"].as_str().unwrap_or(""))?;
                    }
                }
            }
        }
    }
    if let Some(log) = &exchange { log.usage(&response)?; }
    let mut parsed = finish(response)?;
    parsed.message.response_scope = Some(response_scope(provider));
    if sse {
        if !parsed.message.text.starts_with(&streamed) {
            bail!("Responses text disagrees with streamed output");
        }
        delta(&parsed.message.text[streamed.len()..])?;
    } else {
        delta(&parsed.message.text)?;
    }
    if let Some(log) = &mut exchange {
        log.finish("completed")?;
    }
    Ok(parsed)
}
fn finish(response: Value) -> Result<Response> {
    if response["status"] != "completed" {
        bail!("Responses request did not complete; no tools were executed");
    }
    let usage = &response["usage"];
    let usage = usage.is_object().then(|| json!({"input_tokens":usage["input_tokens"],"output_tokens":usage["output_tokens"],"cached_input_tokens":usage["input_tokens_details"]["cached_tokens"],"reasoning_tokens":usage["output_tokens_details"]["reasoning_tokens"]}));
    let items = response["output"]
        .as_array()
        .context("Missing Responses output")?;
    let mut message = Message::text("assistant", "");
    let mut ids = HashSet::new();
    for item in items {
        match item["type"].as_str() {
            Some("message") => {
                if item.get("status").is_some_and(|s| s != "completed") {
                    bail!("Incomplete output message");
                }
                for part in item["content"]
                    .as_array()
                    .context("Missing message content")?
                {
                    match part["type"].as_str() {
                        Some("output_text") => message
                            .text
                            .push_str(part["text"].as_str().context("Missing output text")?),
                        Some("refusal") => message
                            .text
                            .push_str(part["refusal"].as_str().context("Missing refusal")?),
                        _ => bail!("Unsupported Responses message content"),
                    }
                }
            }
            Some("function_call") => {
                if item.get("status").is_some_and(|s| s != "completed") {
                    bail!("Incomplete function call; no tools were executed");
                }
                let id = item["call_id"]
                    .as_str()
                    .filter(|s| !s.is_empty())
                    .context("Missing tool call ID")?;
                if !ids.insert(id.to_string()) || ids.len() > 128 {
                    bail!("Duplicate or excessive tool calls");
                }
                let arguments = crate::provider::tool_arguments(
                    item["arguments"]
                        .as_str()
                        .context("Missing tool arguments")?,
                    usage.clone(),
                )?;
                message.calls.push(Call {
                    id: id.into(),
                    name: item["name"]
                        .as_str()
                        .filter(|s| !s.is_empty())
                        .context("Missing tool name")?
                        .into(),
                    arguments,
                });
            }
            Some("reasoning") => {}
            _ => bail!("Unsupported Responses output item; no tools were executed"),
        }
    }
    message.response_items = items.clone();
    Ok(Response { message, usage })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn large_kimi_image_history_keeps_native_wire_prefix_through_eight_captures() {
        let mut provider=Provider::new("test".into(),"https://api.kimi.com/coding/v1".into(),"k3.1-pro".into()).unwrap();
        provider.kind=crate::config::ProviderKind::KimiCode;
        provider.context_overrides.insert("k3.1-pro".into(),crate::context_budget::Limits{context_window:1_048_576,max_output_tokens:None,max_input_tokens:None});
        let mut history=vec![Message::text("user","Inspect these actual observations")];
        let mut previous=vec![];
        for index in 0..8 {
            let output=json!([{"type":"reasoning","id":format!("reason-{index}"),"summary":[],"encrypted_content":format!("opaque-{index}")},
                {"type":"function_call","id":format!("function-{index}"),"call_id":format!("call-{index}"),"name":"view_image","arguments":"{\"path\":\"frame.png\"}"}]);
            let assistant=finish(json!({"status":"completed","output":output})).unwrap().message;
            let mut result=Message::result(&assistant.calls[0],"actual observation".into());
            result.images.push(crate::protocol::Attachment{name:format!("frame-{index}.png"),mime:"image/png".into(),base64:"AAAA".into()});
            history.extend([assistant,result]);
            let projected=provider.model_history(&history);
            let request=body(&provider,&projected,&[]);let input=request["input"].as_array().unwrap();
            assert_eq!(&input[..previous.len()],previous.as_slice());
            assert!(input.iter().any(|item|item["encrypted_content"]=="opaque-0"));
            previous=input.clone();
        }
        assert_eq!(previous.iter().flat_map(|m|m["content"].as_array().into_iter().flatten()).filter(|b|b["type"]=="input_image").count(),8);
        assert_eq!(history.iter().map(|m|m.images.len()).sum::<usize>(),8);
    }

    #[test]
    fn reasoning_and_calls_survive_serialization_and_replay() {
        let items = json!([{"type":"reasoning","id":"rs_1","summary":[],"encrypted_content":"opaque"},{"type":"function_call","id":"fc_1","call_id":"call_1","name":"read_file","arguments":"{\"path\":\"a\"}"}]);
        let first = finish(json!({"status":"completed","output":items})).unwrap();
        let persisted: Message =
            serde_json::from_slice(&serde_json::to_vec(&first.message).unwrap()).unwrap();
        let result = Message::result(&persisted.calls[0], "ok".into());
        let p = Provider::new("key".into(), "http://localhost/v1".into(), "model".into()).unwrap();
        let request = body(&p, &[persisted, result], &[]);
        assert_eq!(request["input"][0]["encrypted_content"], "opaque");
        assert_eq!(request["input"][1]["call_id"], "call_1");
        assert_eq!(request["input"][2]["type"], "function_call_output");
        assert!(finish(json!({"status":"incomplete","output":items})).is_err());
    }
}
