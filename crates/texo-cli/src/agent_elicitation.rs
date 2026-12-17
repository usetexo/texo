//! Shared JSON Schema form and URL elicitation mapping for agent panels.
//!
//! Translates ACP `elicitation/create`, Claude `control_request(elicitation)`, and
//! Codex `mcpServer/elicitation/request` payloads into texo's `user_input_required`
//! schema and maps UI answers back into provider `content` payloads.

use serde_json::{Value, json};

const OTHER_SUFFIX: &str = " \u{2014} Other";

pub(crate) fn question_order(key: &str) -> (u8, u64, &str) {
    match key
        .strip_prefix('q')
        .and_then(|rest| rest.split('_').next())
        .and_then(|n| n.parse::<u64>().ok())
    {
        Some(index) => (0, index, key),
        None => (1, 0, key),
    }
}

fn schema_of(params: &Value) -> Option<&Value> {
    params
        .get("requestedSchema")
        .or_else(|| params.get("requested_schema"))
}

fn scalar_options(value: &Value, multi: bool) -> Vec<Value> {
    let items = if multi {
        value.pointer("/items/anyOf").or_else(|| value.pointer("/items/enum"))
    } else {
        value.get("oneOf").or_else(|| value.get("enum"))
    };
    if let Some(arr) = items.and_then(Value::as_array) {
        return arr
            .iter()
            .filter_map(|option| {
                if let Some(obj) = option.as_object() {
                    let id_val = obj.get("const").or_else(|| obj.get("value"))?;
                    let label = obj
                        .get("title")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string)
                        .or_else(|| id_val.as_str().map(str::to_string))
                        .unwrap_or_else(|| id_val.to_string());
                    let id = id_val
                        .as_str()
                        .map(str::to_string)
                        .unwrap_or_else(|| id_val.to_string());
                    let description = obj
                        .get("description")
                        .and_then(Value::as_str)
                        .unwrap_or("");
                    Some(json!({
                        "id": id,
                        "label": label,
                        "description": description,
                    }))
                } else {
                    let label = option
                        .as_str()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string)
                        .unwrap_or_else(|| option.to_string());
                    let id = option
                        .as_str()
                        .map(str::to_string)
                        .unwrap_or_else(|| option.to_string());
                    (!label.is_empty()).then(|| json!({
                        "id": id,
                        "label": label,
                        "description": "",
                    }))
                }
            })
            .collect();
    }
    if !multi && value["type"] == "boolean" {
        return vec![
            json!({"id": "true", "label": "Yes", "description": ""}),
            json!({"id": "false", "label": "No", "description": ""}),
        ];
    }
    Vec::new()
}

fn is_plain_string_property(value: &Value) -> bool {
    let type_ok = match value.get("type").and_then(Value::as_str) {
        Some("string") | None => true,
        Some(_) => false,
    };
    type_ok
        && value.get("oneOf").is_none()
        && value.get("anyOf").is_none()
        && value.get("enum").is_none()
        && value.pointer("/items/anyOf").is_none()
        && value.pointer("/items/enum").is_none()
}

fn is_other_title(title: &str, parent_question: &str) -> bool {
    let trimmed = title.trim();
    trimmed.is_empty()
        || trimmed.eq_ignore_ascii_case("other")
        || trimmed == "其他"
        || trimmed.ends_with(OTHER_SUFFIX)
        || trimmed.ends_with(" - Other")
        || trimmed.ends_with(" (Other)")
        || (!parent_question.is_empty() && trimmed.starts_with(parent_question))
}

fn property_question_title(key: &str, value: &Value) -> Option<String> {
    match value.get("title").and_then(Value::as_str) {
        Some(title) => {
            let trimmed = title.trim();
            (!trimmed.is_empty()).then(|| trimmed.to_string())
        }
        None => Some(
            value
                .get("description")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or(key)
                .to_string(),
        ),
    }
}

pub(crate) fn form_question(request_id: String, source: &str, params: &Value) -> Option<Value> {
    let schema = schema_of(params)?;
    let properties = schema.get("properties")?.as_object()?;
    let required: Vec<&str> = schema
        .get("required")
        .and_then(Value::as_array)
        .map(|ids| ids.iter().filter_map(Value::as_str).collect())
        .unwrap_or_default();

    let mut choice_props: Vec<(&String, &Value, Vec<Value>)> = properties
        .iter()
        .filter_map(|(key, value)| {
            let multi = value["type"] == "array";
            let options = scalar_options(value, multi);
            (!options.is_empty()).then_some((key, value, options))
        })
        .collect();
    choice_props.sort_by(|a, b| question_order(a.0).cmp(&question_order(b.0)));

    let choice_count = choice_props.len();
    let mut other_map: std::collections::HashMap<String, String> = std::collections::HashMap::new();
    let mut consumed_other: std::collections::HashSet<String> = std::collections::HashSet::new();

    for (parent_key, parent_value, _) in &choice_props {
        let Some(parent_question) = property_question_title(parent_key, parent_value) else {
            continue;
        };
        let is_candidate = |other_key: &str, other_value: &Value| {
            other_key != parent_key.as_str()
                && is_plain_string_property(other_value)
                && !required.contains(&other_key)
                && !consumed_other.contains(other_key)
        };
        let exact_suffixes = [
            format!("{parent_key}__other"),
            format!("{parent_key}_other"),
            format!("{parent_key}-other"),
            format!("{parent_key}Other"),
        ];
        let matched = properties
            .iter()
            .find(|(other_key, other_value)| {
                is_candidate(other_key, other_value)
                    && exact_suffixes.iter().any(|s| s == other_key.as_str())
            })
            .or_else(|| {
                let prefix = format!("{parent_key}_");
                let exact_title = format!("{parent_question}{OTHER_SUFFIX}");
                properties.iter().find(|(other_key, other_value)| {
                    is_candidate(other_key, other_value)
                        && ((other_key.contains("__other")
                            && other_key.starts_with(&prefix)
                            && other_value["title"]
                                .as_str()
                                .is_some_and(|t| is_other_title(t, &parent_question)))
                            || other_value["title"]
                                .as_str()
                                .is_some_and(|t| t == exact_title))
                })
            })
            .or_else(|| {
                (choice_count == 1).then(|| {
                    properties.iter().find(|(other_key, other_value)| {
                        is_candidate(other_key, other_value)
                            && other_key.eq_ignore_ascii_case("other")
                            && other_value["title"]
                                .as_str()
                                .is_none_or(|t| is_other_title(t, &parent_question))
                    })
                })?
            })
            .map(|(other_key, _)| other_key.to_string());

        if let Some(other_key) = matched {
            consumed_other.insert(other_key.clone());
            other_map.insert((*parent_key).clone(), other_key);
        }
    }

    let mut steps: Vec<(&String, &Value)> = properties
        .iter()
        .filter(|(key, _)| !consumed_other.contains(key.as_str()))
        .collect();
    if steps.is_empty() {
        return None;
    }
    steps.sort_by(|a, b| question_order(a.0).cmp(&question_order(b.0)));

    let mut questions = Vec::new();
    for (key, value) in steps {
        let question = property_question_title(key, value)?;
        let multi = value["type"] == "array";
        let options = scalar_options(value, multi);
        let other = other_map.get(key).cloned();
        let allow_other = other.is_some() || options.is_empty();
        let mut q = json!({
            "id": key,
            "header": "问题",
            "question": question,
            "options": options,
            "multi_select": multi,
            "other_field": other,
            "allow_other": allow_other,
            "required": required.contains(&key.as_str()),
        });
        if !multi
            && let Some(kind) = value["type"].as_str()
            && matches!(kind, "boolean" | "integer" | "number")
        {
            q["schema_type"] = Value::String(kind.to_string());
        }
        questions.push(q);
    }
    Some(json!({
        "source": source,
        "request_id": request_id,
        "questions": questions,
    }))
}

pub(crate) fn url_question(request_id: String, source: &str, params: &Value) -> Option<Value> {
    if !matches!(
        params.get("mode").and_then(Value::as_str),
        Some("url" | "openai/url" | "openaiUrl")
    ) {
        return None;
    }
    let url = params
        .get("url")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())?;
    let server = params
        .get("mcp_server_name")
        .or_else(|| params.get("serverName"))
        .or_else(|| params.pointer("/_meta/connector_name"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("MCP");
    let message = params
        .get("message")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("External confirmation or authentication required");
    Some(json!({
        "source": source,
        "mode": "url",
        "request_id": request_id,
        "questions": [{
            "id": "url_confirm",
            "header": server,
            "question": format!("{message}\n\nURL: {url}"),
            "options": [
                {"id": "accept", "label": "Continue / Confirm", "description": url},
                {"id": "cancel", "label": "Cancel", "description": ""},
            ],
            "multi_select": false,
            "allow_other": false,
            "required": true,
        }],
    }))
}

pub(crate) fn is_url_accepted(answers: &Value) -> bool {
    let Some(obj) = answers.as_object() else {
        return false;
    };
    let val = obj
        .get("url_confirm")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim();
    !val.is_empty() && !val.eq_ignore_ascii_case("cancel")
}

fn coerce_scalar(token: &str, schema_type: Option<&str>) -> Option<Value> {
    match schema_type {
        Some("boolean") => match token.trim().to_ascii_lowercase().as_str() {
            "true" | "yes" | "1" | "是" => Some(Value::Bool(true)),
            "false" | "no" | "0" | "否" => Some(Value::Bool(false)),
            _ => None,
        },
        Some("integer") => token.trim().parse::<i64>().ok().map(|n| json!(n)),
        Some("number") => token
            .trim()
            .parse::<f64>()
            .ok()
            .filter(|n| n.is_finite())
            .and_then(|n| serde_json::Number::from_f64(n).map(Value::Number)),
        _ => Some(Value::String(token.to_string())),
    }
}

fn match_leading_option(remaining: &str, options: &[Value]) -> Option<(String, usize)> {
    let mut candidates: Vec<(&str, &str, bool)> = Vec::new();
    for opt in options {
        let Some(id) = opt["id"].as_str().filter(|s| !s.is_empty()) else {
            continue;
        };
        candidates.push((id, id, true));
        if let Some(label) = opt["label"].as_str().filter(|s| !s.is_empty()) {
            let unique = options
                .iter()
                .filter(|other| other["label"].as_str() == Some(label))
                .take(2)
                .count()
                == 1;
            if unique {
                candidates.push((label, id, false));
            }
        }
    }
    candidates.sort_by(|a, b| b.0.len().cmp(&a.0.len()).then_with(|| b.2.cmp(&a.2)));

    for (token, id, _) in candidates {
        if let Some(after) = remaining.strip_prefix(token) {
            if after.is_empty() {
                return Some((id.to_string(), remaining.len()));
            }
            let ws_len = after.len() - after.trim_start().len();
            if after[ws_len..].starts_with(',') {
                let after_comma = &after[ws_len + 1..];
                let trailing_ws = after_comma.len() - after_comma.trim_start().len();
                return Some((id.to_string(), token.len() + ws_len + 1 + trailing_ws));
            }
        }
    }
    None
}

pub(crate) fn map_form_content(question: &Value, command: &Value) -> Option<Value> {
    let answers = command["answers"].as_object()?;
    let mut content = serde_json::Map::new();
    for q in question["questions"].as_array()? {
        let id = q["id"].as_str()?;
        let answer = answers.get(id).and_then(Value::as_str).unwrap_or("").trim();
        let options = q["options"].as_array().map(Vec::as_slice).unwrap_or(&[]);
        let other = q["other_field"].as_str();
        let schema_type = q["schema_type"].as_str();
        if answer.is_empty() {
            if q["required"] == true {
                return None;
            }
            continue;
        }
        if options.is_empty() {
            content.insert(id.to_string(), coerce_scalar(answer, schema_type)?);
            continue;
        }
        let resolve = |token: &str| {
            if let Some(option) = options.iter().find(|o| o["id"].as_str() == Some(token)) {
                return option["id"].as_str().map(str::to_string);
            }
            let mut same = options.iter().filter(|o| o["label"].as_str() == Some(token));
            match (same.next(), same.next()) {
                (Some(option), None) => option["id"].as_str().map(str::to_string),
                _ => None,
            }
        };
        if q["multi_select"] == true {
            let mut ids: Vec<Value> = Vec::new();
            let mut rest: Vec<&str> = Vec::new();
            let mut remaining = answer;
            while !remaining.is_empty() {
                if let Some((option, consumed)) = match_leading_option(remaining, options) {
                    let option = Value::String(option);
                    if !ids.contains(&option) {
                        ids.push(option);
                    }
                    remaining = &remaining[consumed..];
                } else if let Some((head, tail)) = remaining.split_once(", ") {
                    let trimmed = head.trim();
                    if !trimmed.is_empty() {
                        rest.push(trimmed);
                    }
                    remaining = tail.trim_start();
                } else {
                    let trimmed = remaining.trim();
                    if !trimmed.is_empty() {
                        rest.push(trimmed);
                    }
                    break;
                }
            }
            if !rest.is_empty() {
                content.insert(other?.to_string(), json!(rest.join(", ")));
            }
            content.insert(id.to_string(), Value::Array(ids));
        } else {
            match resolve(answer) {
                Some(option) => {
                    content.insert(id.to_string(), coerce_scalar(&option, schema_type)?);
                }
                None => {
                    content.insert(other?.to_string(), json!(answer));
                }
            }
        }
    }
    (!content.is_empty()).then(|| Value::Object(content))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maps_enum_boolean_integer_and_url_elicitations() {
        let params = json!({
            "mode": "form",
            "requestedSchema": {
                "type": "object",
                "required": ["env", "confirm"],
                "properties": {
                    "env": { "type": "string", "title": "Environment", "enum": ["dev", "prod"] },
                    "confirm": { "type": "boolean", "description": "Proceed?" },
                    "retries": { "type": "integer", "title": "Retries" },
                    "tags": { "type": "array", "title": "Tags", "items": { "type": "string", "enum": ["a", "b"] } }
                }
            }
        });
        let q = form_question("req-1".into(), "opencode", &params).unwrap();
        assert_eq!(q["questions"][0]["allow_other"], false);
        assert_eq!(q["questions"][1]["allow_other"], false);
        assert_eq!(q["questions"][2]["allow_other"], true);
        assert_eq!(q["questions"][3]["allow_other"], false);
        let content = map_form_content(
            &q,
            &json!({"answers": {"env": "prod", "confirm": "Yes", "retries": "3", "tags": "a, b"}}),
        )
        .unwrap();
        assert_eq!(
            content,
            json!({"env": "prod", "confirm": true, "retries": 3, "tags": ["a", "b"]})
        );
        assert!(map_form_content(&q, &json!({"answers": {"env": "prod"}})).is_none());

        let url_q = url_question(
            "url-1".into(),
            "claude",
            &json!({"mode":"url","mcp_server_name":"github","message":"Auth needed","url":"https://example.com/auth"}),
        )
        .unwrap();
        assert_eq!(url_q["mode"], "url");
        assert_eq!(url_q["questions"][0]["allow_other"], false);
        assert!(is_url_accepted(&json!({"url_confirm": "Continue / Confirm"})));
        assert!(!is_url_accepted(&json!({"url_confirm": "Cancel"})));
    }

    #[test]
    fn folds_antigravity_other_companion_fields_without_losing_standalone_free_text() {
        let single = json!({
            "mode": "form",
            "message": "The agent has a question.",
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "q1": {
                        "type": "string",
                        "title": "请确认最终落地架构：采用单一融合的「运营商 (isp)」维度，还是双卡片共存？",
                        "oneOf": [
                            {"const": "opt1", "title": "(Recommended) 单一统一"},
                            {"const": "opt2", "title": "保留双卡片共存"}
                        ]
                    },
                    "q1_other": {
                        "type": "string",
                        "title": "Other",
                        "description": "Optional free-form answer to: 请确认最终落地架构"
                    }
                }
            }
        });
        let q = form_question("agy-1".into(), "antigravity", &single).unwrap();
        let questions = q["questions"].as_array().unwrap();
        assert_eq!(questions.len(), 1);
        assert_eq!(questions[0]["id"], "q1");
        assert_eq!(questions[0]["other_field"], "q1_other");
        assert_eq!(questions[0]["allow_other"], true);
        assert_eq!(questions[0]["required"], false);
        assert_eq!(
            map_form_content(&q, &json!({"answers": {"q1": "(Recommended) 单一统一"}})).unwrap(),
            json!({"q1": "opt1"})
        );
        assert_eq!(
            map_form_content(&q, &json!({"answers": {"q1": "采用混合方案"}})).unwrap(),
            json!({"q1_other": "采用混合方案"})
        );

        let no_prefix_collision = json!({
            "mode": "form",
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "q1": {"type": "string", "title": "First?", "oneOf": [{"const": "a", "title": "A"}]},
                    "q10": {"type": "string", "title": "Tenth?", "oneOf": [{"const": "b", "title": "B"}]},
                    "q10_other": {"type": "string", "title": "Other"},
                    "q1_other": {"type": "string", "title": "Other"}
                }
            }
        });
        let q_collision = form_question("agy-2".into(), "antigravity", &no_prefix_collision).unwrap();
        let items = q_collision["questions"].as_array().unwrap();
        assert_eq!(items.len(), 2);
        assert_eq!(items[0]["id"], "q1");
        assert_eq!(items[0]["other_field"], "q1_other");
        assert_eq!(items[1]["id"], "q10");
        assert_eq!(items[1]["other_field"], "q10_other");

        let multi_with_comma = json!({
            "mode": "form",
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "q1": {
                        "type": "array",
                        "title": "Pick platforms",
                        "items": {
                            "type": "string",
                            "anyOf": [
                                {"const": "p1", "title": "Mobile (iOS, Android)"},
                                {"const": "p2", "title": "Desktop"}
                            ]
                        }
                    },
                    "q1_other": {"type": "string", "title": "Other"}
                }
            }
        });
        let q_multi = form_question("agy-3".into(), "antigravity", &multi_with_comma).unwrap();
        assert_eq!(
            map_form_content(
                &q_multi,
                &json!({"answers": {"q1": "Mobile (iOS, Android), Desktop, WebGL"}})
            )
            .unwrap(),
            json!({"q1": ["p1", "p2"], "q1_other": "WebGL"})
        );

        let standalone_free = json!({
            "mode": "form",
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "q1_other": {
                        "type": "string",
                        "title": "请描述你想调整的具体目标"
                    }
                }
            }
        });
        let q_free = form_question("agy-4".into(), "antigravity", &standalone_free).unwrap();
        let free_items = q_free["questions"].as_array().unwrap();
        assert_eq!(free_items.len(), 1);
        assert_eq!(free_items[0]["id"], "q1_other");
        assert_eq!(free_items[0]["options"], json!([]));
        assert_eq!(free_items[0]["allow_other"], true);
        assert_eq!(
            map_form_content(&q_free, &json!({"answers": {"q1_other": "降低延迟"}})).unwrap(),
            json!({"q1_other": "降低延迟"})
        );

        let mixed = json!({
            "mode": "form",
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "q1": {"type": "string", "title": "Mode?", "oneOf": [{"const": "fast", "title": "Fast"}]},
                    "q1_other": {"type": "string", "title": "Other"},
                    "q2_other": {"type": "string", "title": "Additional notes?"}
                }
            }
        });
        let q_mixed = form_question("agy-5".into(), "antigravity", &mixed).unwrap();
        let mixed_items = q_mixed["questions"].as_array().unwrap();
        assert_eq!(mixed_items.len(), 2);
        assert_eq!(mixed_items[0]["id"], "q1");
        assert_eq!(mixed_items[0]["other_field"], "q1_other");
        assert_eq!(mixed_items[1]["id"], "q2_other");
        assert_eq!(mixed_items[1]["options"], json!([]));
        assert_eq!(mixed_items[1]["allow_other"], true);

        let bare_other = json!({
            "mode": "form",
            "requestedSchema": {
                "type": "object",
                "properties": {
                    "choice": {"type": "string", "title": "Choose one", "enum": ["alpha", "beta"]},
                    "other": {"type": "string", "title": "Other"}
                }
            }
        });
        let q_bare = form_question("mcp-1".into(), "opencode", &bare_other).unwrap();
        let bare_items = q_bare["questions"].as_array().unwrap();
        assert_eq!(bare_items.len(), 1);
        assert_eq!(bare_items[0]["id"], "choice");
        assert_eq!(bare_items[0]["other_field"], "other");
        assert_eq!(bare_items[0]["allow_other"], true);
    }
}
