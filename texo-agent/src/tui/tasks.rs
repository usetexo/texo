use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::collections::BTreeMap;

#[derive(Default)]
pub struct Tasks {
    foreground: BTreeMap<(String, String), String>,
    background: BTreeMap<String, Value>,
    receipts: BTreeMap<String, (String, String)>,
    epoch: String,
    pub detail: Option<String>,
    selection: Option<String>,
}
impl Tasks {
    pub fn select(&mut self, down: bool) {
        let ids: Vec<_> = self.background.keys().collect();
        if ids.is_empty() {
            self.selection = None;
            return;
        }
        let index = ids
            .iter()
            .position(|id| Some(*id) == self.selection.as_ref())
            .unwrap_or(0);
        self.selection = Some(
            ids[if down {
                (index + 1).min(ids.len() - 1)
            } else {
                index.saturating_sub(1)
            }]
            .clone(),
        );
    }
    pub fn selected(&self) -> Option<&String> {
        self.selection
            .as_ref()
            .filter(|s| self.background.contains_key(*s))
            .or_else(|| self.background.keys().next())
    }

    pub fn event(&mut self, e: &Value) -> bool {
        match e["type"].as_str() {
            Some("session_started") => {
                self.epoch = e["runtime_epoch"].as_str().unwrap_or("").into();
                self.background.clear();
            }
            Some("subagent_started" | "subagent_progress" | "subagent_completed") => {
                let key = (
                    e["parent_call"].as_str().unwrap_or("").into(),
                    e["agent_id"]
                        .as_str()
                        .map(str::to_owned)
                        .unwrap_or_else(|| e["index"].to_string()),
                );
                let status = self.foreground.entry(key).or_default();
                if e["type"] == "subagent_started" {
                    *status = format!("running · {}", e["task"].as_str().unwrap_or(""))
                } else if e["type"] == "subagent_progress" {
                    *status = format!(
                        "running · {}",
                        e["message"].as_str().or(e["text"].as_str()).unwrap_or("")
                    );
                } else {
                    status.push_str(&format!(
                        " → {} · {}",
                        if e["result"]["ok"] == true {
                            "completed"
                        } else {
                            "failed"
                        },
                        crate::tools::clip(&e["result"].to_string())
                    ));
                }
            }
            Some("tasks_updated") => {
                if let Some(list) = e["tasks"].as_array() {
                    self.background.clear();
                    for task in list {
                        self.store(task);
                    }
                }
            }
            Some("notice") if !e["tasks"].is_null() => {
                let value = &e["tasks"];
                if let Some(list) = value["tasks"].as_array() {
                    self.background.clear();
                    for task in list {
                        self.store(task);
                    }
                } else if value["delivered"] == true {
                    self.receipts.insert(
                        "legacy".into(),
                        (String::new(), "控制已投递 · 旧版未提供消费回执".into()),
                    );
                } else if value["task"].is_object() {
                    self.store(&value["task"]);
                }
            }
            Some("task_control_error" | "task_control_storage_error") => {
                self.receipts.insert(
                    e["request_id"].as_str().unwrap_or("storage").into(),
                    (
                        self.receipts
                            .get(e["request_id"].as_str().unwrap_or(""))
                            .map(|r| r.0.clone())
                            .unwrap_or_default(),
                        e["message"].as_str().unwrap_or("Control failed").into(),
                    ),
                );
            }
            Some("task_control_receipt") => {
                let r = &e["request"];
                let phase = match e["phase"].as_str().unwrap_or("?") {
                    "admitted" => "控制已投递",
                    "confirmed"
                        if (r["action"] == "task_reply"
                            && e["receipt_version"].as_u64().unwrap_or(0) < 2)
                            || (r["action"] == "task_stop"
                                && e["receipt_version"].as_u64().unwrap_or(0) < 3) =>
                    {
                        "消费未确认"
                    }
                    "confirmed" => "控制已消费",
                    other => other,
                };
                self.receipts.insert(
                    r["request_id"].as_str().unwrap_or("").into(),
                    (
                        r["task_id"].as_str().unwrap_or("").into(),
                        format!("{phase} · {}", e["detail"].as_str().unwrap_or("")),
                    ),
                );
            }
            _ => return false,
        }
        true
    }
    fn store(&mut self, task: &Value) {
        if let Some(id) = task["id"].as_str() {
            self.background.insert(id.into(), task.clone());
        }
    }
    pub fn command(&mut self, line: &str) -> Result<Value> {
        let Some(crate::protocol::Input::Task {
            action,
            arguments: a,
        }) = crate::jobs::slash(line)?
        else {
            anyhow::bail!("Unknown task command")
        };
        if action == "task_list" {
            self.detail = None;
            return Ok(json!({"type":"task","action":action,"arguments":a}));
        }
        let id = a["task_id"].as_str().context("Missing task ID")?;
        if action == "task_status" {
            self.detail = Some(id.into());
            return Ok(json!({"type":"task","action":action,"arguments":a}));
        }
        let task = self
            .background
            .get(id)
            .context("Read /task status ID first")?;
        if task["control_version"] != 3 {
            self.detail = Some(id.into());
            return Ok(json!({"type":"task","action":action,"arguments":a}));
        }
        let request_id = crate::protocol::id("tui");
        let mut r = json!({"request_id":request_id,"runtime_epoch":self.epoch,"origin":{"window":"tui","source":"terminal","created":request_id},"task_id":id,"task_instance":task["control_instance"],"task_generation":task["generation"],"action":action});
        for field in ["text", "decision", "answers"] {
            if !a[field].is_null() {
                r[field] = a[field].clone()
            }
        }
        if action != "task_stop" && !task["pending"].is_null() {
            let p = &task["pending"];
            let pending_id = p.get("approval_id").unwrap_or(&p["request_id"]);
            ensure!(
                action != "task_reply" || &a["request_id"] == pending_id,
                "Pending request changed"
            );
            r["pending"] = json!({"kind":p["type"],"id":pending_id,"seq":p["seq"]});
        }
        let request: crate::task_control::Request = serde_json::from_value(r.clone())?;
        request.validate()?;
        self.detail = Some(id.into());
        self.receipts
            .insert(request_id, (id.into(), "等待投递回执".into()));
        Ok(json!({"type":"task_control","request":r}))
    }
    pub fn render(&self) -> String {
        let mut lines = vec!["Tasks · 列表快照".into()];
        for ((call, id), s) in &self.foreground {
            lines.push(format!("Foreground {call}/{id} · {s}"));
        }
        for (id, t) in &self.background {
            if self.detail.as_ref().is_some_and(|d| d != id) {
                continue;
            }
            let pending = &t["pending"];
            let state = match pending["type"].as_str() {
                Some("approval_required") => "待审批",
                Some("user_input_required") => "待回答",
                _ => t["state"].as_str().unwrap_or("?"),
            };
            lines.push(format!(
                "{}Background {id} · {state} · {} {}",
                if self.selected() == Some(id) {
                    "› "
                } else {
                    ""
                },
                t["outcome"].as_str().unwrap_or(""),
                t["last_message"].as_str().unwrap_or("")
            ));
            if self.detail.is_some() {
                lines.push(format!(
                    "{}\n{}",
                    t["prompt"].as_str().unwrap_or(""),
                    if pending.is_null() {
                        String::new()
                    } else {
                        pending.to_string()
                    }
                ));
            }
        }
        for (req, (id, s)) in &self.receipts {
            if id.is_empty() || self.detail.as_ref().is_none_or(|d| d == id) {
                lines.push(format!("{id} {req} · {s}"));
            }
        }
        lines.push(
            "↑/↓ select · Enter details · Ctrl-P /task status|stop|send|approve|deny|answer ID …"
                .into(),
        );
        lines.join("\n")
    }
}
