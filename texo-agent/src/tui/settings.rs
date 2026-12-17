//! Session settings are a projection of runtime acknowledgements.
use super::{Action, prompts::uuid};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};

#[derive(Default)]
pub(super) struct Settings {
    config: Value,
    models: Value,
    selected: Value,
    modes: Value,
    mode: String,
    pub filter: String,
    epoch: String,
    pub pool_enabled: bool,
    feedback: String,
    budget_detail: String,
    reviews: std::collections::VecDeque<String>,
}

impl Settings {
    pub fn observe(&mut self, e: &Value) -> bool {
        let kind = e["type"].as_str().unwrap_or_default();
        match kind {
            "session_started" => {
                self.epoch = e["runtime_epoch"].as_str().unwrap_or_default().into();
                self.pool_enabled = e["capabilities"]
                    .as_array()
                    .is_some_and(|caps| caps.iter().any(|c| c == "go_pool_snapshot_v1"));
            }
            "reasoning_budget_adjusted" => {
                self.budget_detail = e["detail"].as_str().unwrap_or_default().into()
            }
            "model_catalog" => self.models = e.clone(),
            "model_selected" => self.selected = e.clone(),
            "permission_modes" => self.modes = e["modes"].clone(),
            "permission_mode_selected" => {
                self.mode = e["mode"].as_str().unwrap_or_default().into();
                self.feedback = format!("权限已确认 · {}", self.mode);
            }
            "configuration_applied" | "configuration_required" => {
                self.config = e.clone();
                self.feedback = if kind == "configuration_applied" {
                    "已确认 · 模型和推理强度用于下一轮".into()
                } else {
                    "等待配置凭据".into()
                };
            }
            "model_selection_error" | "configuration_error" | "permission_mode_error" => {
                self.feedback = e["message"].as_str().unwrap_or("选择失败").into()
            }
            "notice"
                if e["message"]
                    .as_str()
                    .is_some_and(|s| s.contains("思考强度")) =>
            {
                self.feedback = e["message"].as_str().unwrap().into()
            }
            "approval_review_started" | "approval_review_stage" | "approval_reviewed" => {
                if self.reviews.len() == 32 {
                    self.reviews.pop_front();
                }
                self.reviews.push_back(format!(
                    "{} · {} {} {} {}",
                    kind,
                    e["name"].as_str().unwrap_or(""),
                    e["stage"].as_str().unwrap_or(""),
                    e["decision"].as_str().unwrap_or(""),
                    e["reason"].as_str().unwrap_or("")
                ));
            }
            _ => return false,
        }
        true
    }
    pub fn render(&self) -> String {
        let mut lines = vec![
            format!(
                "设置 · 当前 {} / {} · {}",
                self.config["provider"], self.selected["model"], self.feedback
            ),
            format!(
                "推理强度 {} · 权限 {} · {}",
                self.selected["effort"],
                self.mode,
                self.modes
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|m| m["id"].as_str())
                    .collect::<Vec<_>>()
                    .join(" / ")
            ),
            format!(
                "当前 Base URL {} · 凭据已配置 {}",
                self.config["base_url"], self.config["has_key"]
            ),
            format!(
                "机器默认 {} / {} · {}",
                self.config["machine_default"]["provider"],
                self.config["machine_default"]["model"],
                self.config["machine_default"]["base_url"]
            ),
            "apply 应用到当前会话 · save 同时保存为机器默认 · Ctrl-P 输入命令".into(),
            "/models [搜索词] · /models refresh · /model ID · /effort LEVEL · /mode MODE".into(),
            "/config discover|apply|save PROVIDER BASE_URL MODEL · /config reload|reset".into(),
            "/review · /review clear|reset · /review provider|global JSON".into(),
            format!(
                "目录 {} {}",
                self.filter,
                self.models["message"].as_str().unwrap_or("")
            ),
        ];
        if !self.budget_detail.is_empty() {
            lines.insert(2, format!("最近预算调整 · {}", self.budget_detail));
        }
        for m in self.models["models"].as_array().into_iter().flatten() {
            let row = format!(
                "{} · {} · efforts {} · default {}",
                m["id"].as_str().unwrap_or(""),
                m["provider"]
                    .as_str()
                    .or(self.config["provider"].as_str())
                    .unwrap_or(""),
                m["efforts"],
                m["default_effort"]
            );
            if row.to_lowercase().contains(&self.filter.to_lowercase()) {
                lines.push(row);
            }
        }
        lines.join("\n")
    }
    pub fn review(&self) -> String {
        format!(
            "Auto 审核 · 来源 {}\n有效配置 {}\n供应商例外 {}\n全局默认 {}\n/review clear 清除例外 · reset 恢复默认 · provider|global JSON 保存\n{}",
            self.config["review_source"],
            self.config["effective_permission_review"],
            self.config["permission_review"],
            self.config["default_permission_review"],
            self.reviews.iter().cloned().collect::<Vec<_>>().join("\n")
        )
    }
    fn configuration(&self, save: bool) -> Value {
        json!({"type":"configure","request_id":uuid(),"runtime_epoch":self.epoch,"provider":self.config["provider"],
            "model":self.config["model"],"base_url":self.config["base_url"],"api_key":"","save":save})
    }
    pub fn profile(&mut self, arg: &str) -> Result<Value> {
        ensure!(self.pool_enabled, "当前 runtime 未声明号池能力");
        let (verb, id) = arg.split_once(' ').unwrap_or((arg, ""));
        ensure!(
            (verb == "auto" && id.is_empty()) || (matches!(verb, "pin" | "save") && !id.is_empty()),
            "Use /pool pin ALIAS, auto, or save ALIAS|auto"
        );
        let mut cmd = self.configuration(verb == "save");
        cmd["profile_id"] = json!(if verb == "auto" || verb == "save" && id == "auto" {
            ""
        } else {
            id
        });
        Ok(cmd)
    }
    pub fn action(&mut self, verb: &str, arg: &str) -> Result<Action> {
        match verb {
            "/model" | "/mode" | "/effort" => {
                if verb == "/mode" {
                    ensure!(
                        self.modes
                            .as_array()
                            .is_some_and(|a| a.iter().any(|m| m["id"] == arg)),
                        "未知权限模式"
                    );
                }
                self.feedback = format!("等待确认 · {arg}");
                Ok(Action::Send(match verb {
                    "/mode" => json!({"type":"select_permission_mode","mode":arg,"remember":false}),
                    "/effort" => json!({"type":"select_model","effort":arg,"remember":false}),
                    _ => json!({"type":"select_model","model":arg,"remember":false}),
                }))
            }
            "/config" => {
                if arg == "reload" {
                    return Ok(Action::Send(
                        json!({"type":"reload_configuration","config_path":self.config["config_path"]}),
                    ));
                }
                if arg == "reset" {
                    return Ok(Action::Send(json!({"type":"reset_configuration"})));
                }
                let fields = arg.split_whitespace().collect::<Vec<_>>();
                ensure!(
                    fields.len() == 4 && matches!(fields[0], "apply" | "save" | "discover"),
                    "Use /config apply|save|discover PROVIDER BASE_URL MODEL"
                );
                let _: crate::config::ProviderKind =
                    serde_json::from_value(json!(fields[1])).context("Unknown provider")?;
                let mut cmd = self.configuration(fields[0] == "save");
                for (field, val) in ["provider", "base_url", "model"]
                    .into_iter()
                    .zip(&fields[1..])
                {
                    cmd[field] = json!(val);
                }
                if fields[0] == "discover" {
                    cmd["type"] = json!("discover");
                    cmd["config_path"] = self.config["config_path"].clone();
                }
                Ok(Action::Credential(cmd))
            }
            "/review" => {
                let (kind, params) = arg.split_once(' ').unwrap_or((arg, ""));
                let mut cmd = self.configuration(true);
                match kind {
                    "clear" => cmd["permission_review"] = json!({}),
                    "reset" => {
                        cmd["permission_review"] = json!({});
                        cmd["global_permission_review"] = json!({});
                    }
                    "provider" | "global" => {
                        let settings: crate::config::PermissionReview =
                            serde_json::from_str(params).context("Invalid review settings")?;
                        settings.validate()?;
                        cmd[if kind == "global" {
                            "global_permission_review"
                        } else {
                            "permission_review"
                        }] = json!(settings);
                    }
                    _ => bail!("Use /review clear|reset or /review provider|global JSON"),
                }
                Ok(Action::Send(cmd))
            }
            _ => bail!("Unknown settings command"),
        }
    }
}

pub(super) async fn discover(cmd: &Value) -> Result<String> {
    use std::process::Stdio;
    use tokio::{io::AsyncWriteExt, process::Command};
    let mut process = Command::new(std::env::current_exe()?);
    if let Some(path) = cmd["config_path"]
        .as_str()
        .filter(|p| std::path::Path::new(p).exists())
    {
        process.args(["--config", path]);
    }
    let mut child = process
        .args(["settings", "models"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .spawn()?;
    let draft = json!({"provider":cmd["provider"],"base_url":cmd["base_url"],"model":cmd["model"],"api_key":cmd["api_key"]});
    let mut input = serde_json::to_vec(&draft)?;
    input.push(b'\n');
    child
        .stdin
        .take()
        .context("Missing discovery stdin")?
        .write_all(&input)
        .await?;
    let out = child.wait_with_output().await?;
    let result: Value = serde_json::from_slice(&out.stdout).context("Discovery failed")?;
    ensure!(result["ok"] == true, "模型发现失败，请核对通道、地址和凭据");
    Ok(format!(
        "发现模型\n{}",
        result["models"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .collect::<Vec<_>>()
            .join("\n")
    ))
}
