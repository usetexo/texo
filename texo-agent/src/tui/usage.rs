use serde_json::Value;
fn number(v: &Value) -> String {
    if v.is_number() {
        v.to_string()
    } else {
        "未提供".into()
    }
}
#[derive(Default)]
pub struct Usage {
    tokens: Value,
    context: Value,
    windows: Value,
    multiplier: Value,
    model: String,
    catalog: Value,
}
impl Usage {
    pub fn event(&mut self, e: &Value) -> bool {
        match e["type"].as_str() {
            Some("model_usage") if e["purpose"].is_null() => self.tokens = e["usage"].clone(),
            Some("context_usage") => self.context = e.clone(),
            Some("rate_limit") => self.windows = e["windows"].clone(),
            Some("model_catalog") => self.catalog = e["models"].clone(),
            Some("model_selected") => {
                let model = e["model"].as_str().unwrap_or("");
                if model != self.model {
                    self.context = Value::Null;
                    self.model = model.into();
                }
                self.multiplier =
                    e["effort_costs"][e["effort"].as_str().unwrap_or("default")].clone()
            }
            _ => return false,
        }
        true
    }
    pub fn render(&self) -> String {
        let tokens = |a: &str, b: &str| {
            number(
                self.tokens
                    .get(a)
                    .filter(|v| !v.is_null())
                    .unwrap_or(&self.tokens[b]),
            )
        };
        let windows = self
            .windows
            .as_array()
            .into_iter()
            .flatten()
            .map(|w| {
                format!(
                    "{} · {} · reset {}",
                    w["label"].as_str().unwrap_or("?"),
                    w["utilization"]
                        .as_f64()
                        .map(|r| format!("{:.1}%", r * 100.))
                        .unwrap_or_else(|| "未提供".into()),
                    w["resets_at"].as_str().unwrap_or("未提供")
                )
            })
            .collect::<Vec<_>>();
        let capacity = self.context["context_window"]
            .as_u64()
            .or_else(|| {
                self.catalog
                    .as_array()?
                    .iter()
                    .find(|m| m["id"] == self.model)?["context_window"]
                    .as_u64()
            })
            .map(|n| n.to_string())
            .unwrap_or_else(|| "未提供".into());
        format!(
            "Usage\nToken · input {} · output {}\nContext · {} / {}\n套餐窗口 · {}\n成本倍数 · {}",
            tokens("prompt_tokens", "input_tokens"),
            tokens("completion_tokens", "output_tokens"),
            number(&self.context["used_tokens"]),
            capacity,
            if windows.is_empty() {
                "未提供".into()
            } else {
                windows.join("\n")
            },
            self.multiplier
                .as_f64()
                .map(|v| format!("{v}×"))
                .unwrap_or_else(|| "未提供".into())
        )
    }
}
