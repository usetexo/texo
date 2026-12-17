use serde_json::Value;
#[derive(Default)]
pub struct Host(Option<Value>);
impl Host {
    pub fn update(&mut self, e: &Value) {
        self.0 = Some(e.clone())
    }
    pub fn render(&self) -> String {
        ["browser", "computer"]
            .map(|name| {
                let state = self.0.as_ref().map(|v| &v[name]);
                let label = match state.and_then(|v| v["connected"].as_bool()) {
                    None => "等待宿主状态",
                    Some(false) => "未连接 · 不可用",
                    Some(true) if state.unwrap()["executable"] == true => "已连接 · 可用",
                    Some(true) => "已连接 · 不可执行",
                };
                format!("{name} · {label}")
            })
            .join("\n")
    }
}
