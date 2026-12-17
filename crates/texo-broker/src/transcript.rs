//!
//!
//!
//!
//!
//!

use std::path::PathBuf;

use anyhow::{Result, bail};
use texo_proto::model::{AgentSession, AgentTool};
use texo_proto::transcript::{Turn, TurnRole, ToolCall};
use serde_json::Value;

///
const DEFAULT_LIMIT: usize = 40;

pub fn read(agent: &AgentSession, limit: Option<usize>) -> Result<Vec<Turn>> {
    match &agent.tool {
        AgentTool::Claude => {}
        AgentTool::Codex => {
            bail!("Codex transcript support is not implemented for this format")
        }
        AgentTool::Antigravity => bail!("View Antigravity terminal conversations in the terminal; use the Antigravity panel for native conversations"),
        AgentTool::OpenCode => bail!("View OpenCode terminal conversations in the terminal; use the OpenCode panel for native conversations"),
        AgentTool::Kimi => bail!("View Kimi Code terminal conversations in the terminal; use the Kimi Code panel for native conversations"),
        AgentTool::Grok => bail!("View Grok Build terminal conversations in the terminal; use the Grok Build panel for native conversations"),
        AgentTool::MiniMax => bail!("View MiniMax Code terminal conversations in the terminal; use the MiniMax Code panel for native conversations"),
        AgentTool::DeepSeekTui => bail!("View DeepSeek TUI terminal conversations in the terminal; use the DeepSeek panel for native conversations"),
        AgentTool::Unknown(name) => bail!("This version does not support {name} transcripts"),
    }
    let path = match find_claude(&agent.id)? {
        Some(p) => p,
        None => bail!("Cannot find transcript for {}", agent.id),
    };
    let raw = std::fs::read_to_string(&path)?;
    Ok(parse_claude(&raw, limit.unwrap_or(DEFAULT_LIMIT)))
}

fn find_claude(id: &str) -> Result<Option<PathBuf>> {
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        return Ok(None);
    };
    let projects = home.join(".claude").join("projects");
    let Ok(entries) = std::fs::read_dir(&projects) else {
        return Ok(None);
    };
    let name = format!("{id}.jsonl");
    for entry in entries.flatten() {
        let candidate = entry.path().join(&name);
        if candidate.is_file() {
            return Ok(Some(candidate));
        }
    }
    Ok(None)
}

///
///
///
pub fn parse_claude(raw: &str, limit: usize) -> Vec<Turn> {
    let mut turns: Vec<Turn> = Vec::new();

    for line in raw.lines() {
        let Ok(v): Result<Value, _> = serde_json::from_str(line) else {
            continue;
        };
        let kind = v.get("type").and_then(Value::as_str).unwrap_or_default();
        if kind != "user" && kind != "assistant" {
            continue;
        }
        if v.get("isSidechain").and_then(Value::as_bool) == Some(true)
            || v.get("isMeta").and_then(Value::as_bool) == Some(true)
        {
            continue;
        }

        let at = v
            .get("timestamp")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        let role = if kind == "user" {
            TurnRole::User
        } else {
            TurnRole::Assistant
        };

        let content = v.get("message").and_then(|m| m.get("content"));
        let mut text = String::new();
        let mut tools: Vec<ToolCall> = Vec::new();

        match content {
            Some(Value::String(s)) => text.push_str(s),
            Some(Value::Array(blocks)) => {
                for b in blocks {
                    match b.get("type").and_then(Value::as_str) {
                        Some("text") => {
                            if let Some(s) = b.get("text").and_then(Value::as_str) {
                                if !text.is_empty() {
                                    text.push('\n');
                                }
                                text.push_str(s);
                            }
                        }
                        Some("tool_use") => {
                            let name = b
                                .get("name")
                                .and_then(Value::as_str)
                                .unwrap_or("?")
                                .to_string();
                            tools.push(ToolCall {
                                summary: summarize(&name, b.get("input")),
                                name,
                            });
                        }
                        _ => {}
                    }
                }
            }
            _ => {}
        }

        if text.trim().is_empty() && tools.is_empty() {
            continue;
        }

        //
        if let Some(last) = turns.last_mut() {
            if last.role == role {
                if !text.is_empty() {
                    if !last.text.is_empty() {
                        last.text.push('\n');
                    }
                    last.text.push_str(&text);
                }
                last.tools.extend(tools);
                continue;
            }
        }
        turns.push(Turn {
            role,
            at,
            text,
            tools,
        });
    }

    if turns.len() > limit {
        turns.drain(..turns.len() - limit);
    }
    turns
}

fn summarize(name: &str, input: Option<&Value>) -> String {
    let Some(input) = input else {
        return String::new();
    };
    let pick = |k: &str| input.get(k).and_then(Value::as_str).unwrap_or_default();
    let s = match name {
        "Bash" => pick("command"),
        "Read" | "Edit" | "Write" | "NotebookEdit" => pick("file_path"),
        "Glob" | "Grep" => pick("pattern"),
        "WebFetch" => pick("url"),
        "Task" | "Agent" => pick("description"),
        _ => "",
    };
    let s = s.trim();
    let one_line: String = s.chars().map(|c| if c == '\n' { ' ' } else { c }).collect();
    if one_line.chars().count() > 80 {
        one_line.chars().take(79).chain(['…']).collect()
    } else {
        one_line
    }
}

pub fn session_transcript(agent: Option<&AgentSession>, limit: Option<usize>) -> Result<Vec<Turn>> {
    match agent {
        Some(a) => read(a, limit),
        None => bail!("This session has no agent conversation (not a Claude / Codex session)"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = r#"
{"type":"user","timestamp":"t1","message":{"role":"user","content":"帮我改个 bug"}}
{"type":"assistant","timestamp":"t2","message":{"role":"assistant","content":[{"type":"thinking","thinking":"很长的思考…"},{"type":"text","text":"好，我看一下"},{"type":"tool_use","name":"Bash","input":{"command":"ls -la\n第二行"}}]}}
{"type":"user","timestamp":"t3","isMeta":true,"message":{"role":"user","content":"<local-command-caveat>…"}}
{"type":"assistant","timestamp":"t4","isSidechain":true,"message":{"role":"assistant","content":[{"type":"text","text":"子 agent 说的话"}]}}
{"type":"file-history-snapshot","timestamp":"t5"}
"#;

    #[test]
    fn thinking_stays_out_and_tool_calls_keep_only_a_summary() {
        let turns = parse_claude(SAMPLE, 100);
        assert_eq!(turns.len(), 2, "meta / sidechain / 非对话行都该被丢掉");
        assert_eq!(turns[0].text, "帮我改个 bug");
        assert_eq!(turns[1].text, "好，我看一下", "thinking 不进正文");
        assert_eq!(turns[1].tools.len(), 1);
        assert_eq!(turns[1].tools[0].name, "Bash");
        assert_eq!(
            turns[1].tools[0].summary, "ls -la 第二行",
            "摘要要压成一行 —— 换行会把手机上那一行撑坏"
        );
    }

    #[test]
    fn consecutive_same_role_records_become_one_turn() {
        let raw = concat!(
            r#"{"type":"assistant","timestamp":"t1","message":{"content":[{"type":"text","text":"我看一下"}]}}"#, "\n",
            r#"{"type":"assistant","timestamp":"t2","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/a"}}]}}"#, "\n",
            r#"{"type":"assistant","timestamp":"t3","message":{"content":[{"type":"tool_use","name":"Edit","input":{"file_path":"/b"}}]}}"#, "\n",
            r#"{"type":"user","timestamp":"t4","message":{"content":"继续"}}"#, "\n",
        );
        let turns = parse_claude(raw, 100);
        assert_eq!(turns.len(), 2, "三条 assistant 该合成一轮");
        assert_eq!(turns[0].text, "我看一下");
        assert_eq!(turns[0].tools.len(), 2);
        assert_eq!(turns[0].at, "t1", "时间留第一条的 —— 那是这轮开始说话的时刻");
        assert_eq!(turns[1].role, TurnRole::User);
    }

    #[test]
    fn only_the_last_few_turns_come_back() {
        let turns = parse_claude(SAMPLE, 1);
        assert_eq!(turns.len(), 1);
        assert_eq!(turns[0].role, TurnRole::Assistant, "留的是最后那几轮");
    }

    #[test]
    fn a_long_summary_is_cut_not_wrapped() {
        let long = "x".repeat(200);
        let line = format!(
            r#"{{"type":"assistant","timestamp":"t","message":{{"content":[{{"type":"tool_use","name":"Bash","input":{{"command":"{long}"}}}}]}}}}"#
        );
        let turns = parse_claude(&line, 10);
        assert_eq!(turns[0].tools[0].summary.chars().count(), 80);
    }

    #[test]
    fn a_session_without_a_handle_says_so_instead_of_returning_empty() {
        assert!(session_transcript(None, None).is_err());
    }
}
