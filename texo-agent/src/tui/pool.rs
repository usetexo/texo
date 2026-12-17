use serde_json::Value;

#[derive(Default)]
pub(super) struct Pool {
    snapshot: Value,
    received: Option<std::time::Instant>,
}
impl Pool {
    pub fn update(&mut self, event: Value) {
        self.snapshot = event;
        self.received = Some(std::time::Instant::now());
    }
    pub fn render(&self) -> String {
        let snapshot = &self.snapshot;
        let elapsed = self.received.map_or(0, |t| t.elapsed().as_secs());
        let mut lines = vec![format!(
            "Go 号池 · 配置默认 {} ({}) · 当前 {} · 最近尝试 {}",
            snapshot["default_account"].as_str().unwrap_or("—"),
            if snapshot["default_fixed"] == true {
                "固定"
            } else {
                "自动"
            },
            snapshot["fixed"].as_str().unwrap_or("自动号池"),
            snapshot["last_attempted"].as_str().unwrap_or("—")
        )];
        for m in snapshot["members"].as_array().into_iter().flatten() {
            let status = if m["enabled"] != true {
                "不可用".into()
            } else if m["available"] != true && m["cooldown_seconds"] == 0 {
                "缺少凭据".into()
            } else if m["available"] == true {
                "可用".into()
            } else {
                format!(
                    "冷却 {}s · 限额 {}",
                    m["cooldown_seconds"]
                        .as_u64()
                        .unwrap_or_default()
                        .saturating_sub(elapsed),
                    m["limit_status"]
                        .as_u64()
                        .map(|n| n.to_string())
                        .unwrap_or_else(|| "quota".into())
                )
            };
            lines.push(format!("{} · {status}", m["alias"].as_str().unwrap_or("?")));
        }
        lines.push("/pool pin ALIAS · /pool auto · /pool save ALIAS|auto".into());
        lines.join("\n")
    }
}
