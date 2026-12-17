use super::viewport::Viewport;
use serde_json::Value;
use std::collections::HashMap;

struct Item {
    row: usize,
    text: String,
    open: bool,
}
#[derive(Default)]
pub struct Transcript {
    items: HashMap<(bool, String), Item>,
    last_thought: Option<String>,
    plan: Option<usize>,
}

fn legacy_plan(text: &str) -> Option<Value> {
    if !text.trim_start().starts_with('[') {
        return None;
    }
    let entries: Option<Vec<_>> = text
        .trim()
        .lines()
        .take(51)
        .map(|line| {
            let (status, step) = line.strip_prefix('[')?.split_once("] ")?;
            Some(serde_json::json!({"step":step,"status":status}))
        })
        .collect();
    texo_agent_protocol::plan_steps(&Value::Array(entries?), "step")
}

impl Transcript {
    pub fn event(&mut self, e: &Value, view: &mut Viewport) -> bool {
        let kind = e["type"].as_str().unwrap_or("");
        if kind == "session_started" || kind == "turn_started" {
            self.items.retain(|(thought, _), _| *thought);
            return false;
        }
        let steps = match kind {
            "plan_updated" => texo_agent_protocol::plan_steps(&e["steps"], "step"),
            "notice" => legacy_plan(e["message"].as_str().unwrap_or("")),
            _ => None,
        };
        if let Some(Value::Array(steps)) = steps {
            let done = steps.iter().filter(|s| s["status"] == "completed").count();
            let mut plan = format!("Plan · {done}/{}", steps.len());
            for step in &steps {
                plan.push_str(&format!(
                    "\n{} · {}",
                    step["status"].as_str().unwrap_or("?"),
                    step["step"].as_str().unwrap_or("")
                ));
            }
            if let Some(i) = self.plan {
                view.replace(i, &plan)
            } else {
                self.plan = Some(view.push(&plan));
            }
            return true;
        }
        if !matches!(
            kind,
            "assistant_delta" | "assistant_message" | "reasoning_delta" | "reasoning_message"
        ) || ["agent_id", "parent_call", "purpose"]
            .iter()
            .any(|k| !e[k].is_null())
        {
            return false;
        }
        let thought = kind.starts_with("reasoning");
        let id = e["item"].as_str().unwrap_or("legacy");
        let item = self
            .items
            .entry((thought, id.into()))
            .or_insert_with(|| Item {
                row: view.push(""),
                text: String::new(),
                open: false,
            });
        let text = e["text"].as_str().unwrap_or("");
        if kind.ends_with("_delta") {
            item.text.push_str(text)
        } else {
            item.text = text.into()
        }
        if thought {
            self.last_thought = Some(id.into());
            Self::draw_thought(item, id, view)
        } else {
            view.replace(item.row, &item.text)
        }
        if !thought && kind.ends_with("_message") {
            self.items.remove(&(false, id.into()));
        }
        true
    }
    fn draw_thought(item: &Item, id: &str, view: &mut Viewport) {
        let body = if item.open { &item.text } else { "[folded]" };
        view.replace(item.row, &format!("Thinking {id} · {body}"));
    }
    pub fn toggle(&mut self, id: &str, view: &mut Viewport) -> anyhow::Result<()> {
        let id = if id.is_empty() {
            self.last_thought.as_deref().unwrap_or("")
        } else {
            id
        };
        let item = self
            .items
            .get_mut(&(true, id.into()))
            .ok_or_else(|| anyhow::anyhow!("No such reasoning item"))?;
        item.open = !item.open;
        Self::draw_thought(item, id, view);
        Ok(())
    }
}
