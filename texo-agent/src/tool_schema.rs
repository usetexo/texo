//! Side-effect-free argument checks before permissions, hooks or checkpoints.
//! Covers the schema vocabulary used by built-in tools. External servers still
//! own validation of schema keywords beyond this structural subset.
use anyhow::{Result, bail};
use serde_json::{Value, json};

pub const VERSION: u32 = 2;

pub fn validate(schema: &Value, value: &Value) -> Result<()> {
    check(schema, value, "arguments", 0)
}

/// Bounded repair facts from the same schema used for validation. These never
/// normalize arguments, perform actions, or make an invalid call acceptable.
pub fn argument_feedback(schema: &Value, value: &Value) -> Value {
    fn locations(schema: &Value, key: &str, path: &str, out: &mut Vec<String>, depth: usize) {
        if depth > 8 || out.len() >= 8 { return; }
        if let Some(properties) = schema["properties"].as_object() {
            for (name, child) in properties {
                let next = format!("{path}.{name}");
                if name == key && out.len() < 8 { out.push(next.clone()); }
                locations(child, key, &next, out, depth + 1);
            }
        }
        if let Some(items) = schema.get("items") { locations(items, key, &format!("{path}[]"), out, depth + 1); }
    }
    fn collect(schema: &Value, value: &Value, root: &Value, path: &str, out: &mut Vec<Value>, depth: usize) {
        if depth > 64 || out.len() >= 16 { return; }
        match value {
            Value::Object(object) if schema["type"] == "object" => {
                for key in schema["required"].as_array().into_iter().flatten().filter_map(Value::as_str) {
                    if !object.contains_key(key) && out.len() < 16 {
                        out.push(json!({"path":format!("{path}.{key}"),"issue":"missing_field"}));
                    }
                }
                for (key, child) in object {
                    if out.len() >= 16 { break; }
                    let next = format!("{path}.{}", key.chars().take(128).collect::<String>());
                    if let Some(property) = schema["properties"].get(key) {
                        collect(property, child, root, &next, out, depth + 1);
                    } else if schema["additionalProperties"] == false {
                        let mut candidates = vec![]; locations(root, key, "arguments", &mut candidates, 0);
                        out.push(json!({"path":next,"issue":"unknown_field","declared_locations":candidates}));
                    }
                }
            }
            Value::Array(array) if schema["type"] == "array" => {
                if let Some(items) = schema.get("items") {
                    for (index, child) in array.iter().enumerate() {
                        if out.len() >= 16 { break; }
                        collect(items, child, root, &format!("{path}[{index}]"), out, depth + 1);
                    }
                }
            }
            _ => {
                if let Err(error) = check(schema, value, path, depth) {
                    out.push(json!({"path":path,"issue":"invalid_value","message":error.to_string()}));
                }
            }
        }
    }
    let mut issues = vec![];
    collect(schema, value, schema, "arguments", &mut issues, 0);
    // Preserve constraints (such as bounds/combinators) not expanded above.
    if issues.is_empty() && let Err(error) = validate(schema, value) {
        issues.push(json!({"path":"arguments","issue":"invalid_value","message":error.to_string()}));
    }
    json!({"issues":issues,"at_limit":issues.len()==16,
        "guidance":"Schema facts only. Correct the original call; no fields were moved, discarded, or accepted automatically."})
}

fn check(s: &Value, v: &Value, path: &str, depth: usize) -> Result<()> {
    if depth > 64 {
        bail!("{path}: arguments nested too deeply");
    }
    if s == &Value::Bool(false) {
        bail!("{path}: value is not allowed");
    }
    for (key, exactly_one) in [("anyOf", false), ("oneOf", true)] {
        if let Some(options) = s[key].as_array() {
            let count = options
                .iter()
                .filter(|s| check(s, v, path, depth + 1).is_ok())
                .count();
            if count == 0 || (exactly_one && count != 1) {
                bail!("{path}: does not match {key}");
            }
        }
    }
    if let Some(options) = s["allOf"].as_array() {
        for option in options {
            check(option, v, path, depth + 1)?;
        }
    }
    if let Some(values) = s["enum"].as_array()
        && !values.contains(v)
    {
        bail!("{path}: value is outside enum; allowed values: {}", serde_json::to_string(values)?);
    }
    if let Some(expected) = s.get("const")
        && expected != v
    {
        bail!("{path}: unexpected constant");
    }
    let matches_type = |t: &str| match t {
        "object" => v.is_object(),
        "array" => v.is_array(),
        "string" => v.is_string(),
        "boolean" => v.is_boolean(),
        "null" => v.is_null(),
        "number" => v.is_number(),
        "integer" => v.is_i64() || v.is_u64(),
        _ => true,
    };
    let valid = match &s["type"] {
        Value::String(t) => matches_type(t),
        Value::Array(types) => types.iter().filter_map(Value::as_str).any(matches_type),
        _ => true,
    };
    if !valid {
        bail!("{path}: expected {}", s["type"]);
    }
    if let Some(obj) = v.as_object() {
        if let Some(required) = s["required"].as_array() {
            for key in required.iter().filter_map(Value::as_str) {
                if !obj.contains_key(key) {
                    bail!("{path}.{key}: required field is missing");
                }
            }
        }
        for (key, value) in obj {
            if let Some(property) = s["properties"].get(key) {
                check(property, value, &format!("{path}.{key}"), depth + 1)?;
            } else if s["additionalProperties"] == false {
                bail!("{path}.{key}: unknown field");
            } else if s["additionalProperties"].is_object() {
                check(&s["additionalProperties"], value, path, depth + 1)?;
            }
        }
    }
    if let Some(array) = v.as_array() {
        bounds(s, array.len() as f64, "minItems", "maxItems", path)?;
        if s["uniqueItems"] == true {
            let mut seen = std::collections::HashSet::new();
            if array.iter().any(|item| !seen.insert(item.to_string())) {
                bail!("{path}: duplicate items are not allowed (uniqueItems)");
            }
        }
        if let Some(items) = s.get("items") {
            for (i, value) in array.iter().enumerate() {
                check(items, value, &format!("{path}[{i}]"), depth + 1)?;
            }
        }
    }
    if let Some(text) = v.as_str() {
        bounds(
            s,
            text.chars().count() as f64,
            "minLength",
            "maxLength",
            path,
        )?;
    }
    if let Some(number) = v.as_f64() {
        bounds(s, number, "minimum", "maximum", path)?;
    }
    Ok(())
}

fn bounds(s: &Value, n: f64, min: &str, max: &str, path: &str) -> Result<()> {
    if s[min].as_f64().is_some_and(|limit| n < limit)
        || s[max].as_f64().is_some_and(|limit| n > limit)
    {
        bail!("{path}: outside declared {min}/{max} bounds; received {n}, {min}={}, {max}={}", s[min], s[max]);
    }
    Ok(())
}

pub fn failure(error: &anyhow::Error) -> Value {
    json!({"ok":false,"error_code":"invalid_tool_arguments","execution_state":"not_executed",
        "error":format!("{error}. Correct the arguments before retrying; no approval or action occurred.")})
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn feedback_lists_independent_errors_and_declared_locations_without_repairing() {
        let schema=json!({"type":"object","additionalProperties":false,"required":["target"],
            "properties":{"target":{"type":"string"},"options":{"type":"object","additionalProperties":false,
                "required":["mode"],"properties":{"mode":{"enum":["safe"]},"flags":{"type":"array","items":{"type":"string"}}}}}});
        let args=json!({"mode":"safe","options":{"mode":"wrong","extra":true}});
        let original=args.clone(); let feedback=argument_feedback(&schema,&args);
        assert_eq!(args,original); assert!(validate(&schema,&args).is_err());
        assert!(feedback["issues"].as_array().unwrap().iter().any(|i|i["path"]=="arguments.target" && i["issue"]=="missing_field"));
        assert!(feedback["issues"].as_array().unwrap().iter().any(|i|i["path"]=="arguments.mode" && i["declared_locations"]==json!(["arguments.options.mode"])));
        assert!(feedback["issues"].as_array().unwrap().iter().any(|i|i["path"]=="arguments.options.mode" && i["issue"]=="invalid_value"));
        let many=Value::Object((0..100).map(|i|(format!("extra_{i}"),Value::Bool(true))).collect());
        assert_eq!(argument_feedback(&schema,&many)["issues"].as_array().unwrap().len(),16);
    }
    #[test]
    fn unique_items_rejects_repeated_declared_sources_and_conditions() {
        let schema = json!({"type":"array","uniqueItems":true,"items":{"type":"string"}});
        assert!(validate(&schema, &json!(["source", "source"])).is_err());
        assert!(validate(&schema, &json!(["source", "other"])).is_ok());
    }
    #[test]
    fn catches_session_missing_path_and_nested_enum_without_effects() {
        let defs = crate::tools::definitions();
        let schema = &defs
            .iter()
            .find(|d| d["function"]["name"] == "write_file")
            .unwrap()["function"]["parameters"];
        assert!(
            validate(schema, &json!({"content":"script", "timeout_seconds":30}))
                .unwrap_err()
                .to_string()
                .contains("path")
        );
        assert!(
            validate(
                schema,
                &json!({"path":"test", "content":"script", "timeout_seconds":30})
            )
            .is_err()
        );
        let schema = json!({"type":"array","maxItems":2,"items":{"type":"object","required":["mode"],"properties":{"mode":{"enum":["read-only"]}}}});
        assert!(validate(&schema, &json!([{"mode":"inherit"}])).is_err());
        assert!(validate(&schema, &json!([{"mode":"read-only"}])).is_ok());
    }
}
