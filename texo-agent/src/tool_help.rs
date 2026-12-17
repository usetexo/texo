//! Static built-in manuals. Reading help neither connects a host nor changes permissions.
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};

pub fn definition() -> Value {
    json!({"type":"function","function":{"name":"tool_help",
        "description":"Read built-in browser, computer or shell usage without executing actions. Omit topic for the full manual and topic index; specify a returned topic for a focused section. Available without a connected host. Help grants no permissions or capabilities.",
        "parameters":{"type":"object","properties":{
            "name":{"type":"string","enum":["browser","computer","shell"]},
            "topic":{"type":"string","minLength":1,"maxLength":64}},
            "required":["name"],"additionalProperties":false}}})
}

pub fn read(args: &Value) -> Result<Value> {
    let name = args["name"].as_str().context("Missing tool name")?;
    let manual = match name {
        "browser" => include_str!("tool_help/browser.md"),
        "computer" => include_str!("tool_help/computer.md"),
        "shell" => include_str!("tool_help/shell.md"),
        _ => bail!("No built-in manual for {name}"),
    };
    let sections = manual.split("\n## ").skip(1)
        .filter_map(|section| section.split_once('\n')).collect::<Vec<_>>();
    let topics = sections.iter().map(|(heading, _)| *heading).collect::<Vec<_>>();
    let topic = args.get("topic").map(|v| v.as_str().context("Invalid help topic")).transpose()?;
    let text = match topic {
        None => manual.trim(),
        Some(topic) => match sections.iter().find(|(heading, _)| *heading == topic) {
            Some((_, text)) => text.trim(),
            None => return Ok(json!({"ok":false,"name":name,"topics":topics,
                "error_code":"unknown_help_topic","error":"Unknown help topic. Choose a listed topic or omit topic for the full manual."})),
        },
    };
    Ok(json!({"ok":true,"name":name,"topic":topic,"topics":topics,"text":text}))
}
