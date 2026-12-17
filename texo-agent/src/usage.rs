use crate::{config::ProviderKind, provider::Provider};
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::sync::mpsc;
pub type Reply = (u64, Result<Value>);
pub struct Monitor {
    generation: u64,
    job: Option<tokio::task::JoinHandle<()>>,
    tx: mpsc::UnboundedSender<Reply>,
    last: Option<Instant>,
    pub snapshot: Value,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Service {
    Go,
    Kimi,
}

impl Service {
    fn plan(self) -> &'static str {
        match self {
            Self::Go => "OpenCode Go",
            Self::Kimi => "Kimi Code",
        }
    }
}

fn service(provider: &Provider) -> Option<Service> {
    if provider.is_go() {
        Some(Service::Go)
    } else if provider.kind == ProviderKind::KimiCode {
        Some(Service::Kimi)
    } else {
        None
    }
}

impl Monitor {
    pub fn new(tx: mpsc::UnboundedSender<Reply>) -> Self {
        Self {
            generation: 0,
            job: None,
            tx,
            last: None,
            snapshot: json!({}),
        }
    }
    pub fn reset(&mut self, provider: Option<&Provider>) {
        self.generation += 1;
        if let Some(job) = self.job.take() {
            job.abort();
        }
        self.last = None;
        let service = provider.and_then(service);
        let supported = service.is_some();
        self.snapshot = json!({"plan":service.map_or("", Service::plan),"windows":[],"replace":true,"supported":supported,"loading":false,"checked_at":null,"message":if supported {""} else {"该服务暂未提供套餐额度接口。"}});
    }
    pub fn start(&mut self, provider: Option<&Provider>, force: bool) -> bool {
        let Some(provider) = provider.filter(|p| service(p).is_some()) else {
            return false;
        };
        if self.job.is_some()
            || self
                .last
                .is_some_and(|t| t.elapsed() < Duration::from_secs(if force { 2 } else { 60 }))
        {
            return false;
        }
        self.last = Some(Instant::now());
        self.snapshot["loading"] = true.into();
        self.snapshot["message"] = "".into();
        let provider = provider.clone();
        let tx = self.tx.clone();
        let generation = self.generation;
        self.job = Some(tokio::spawn(async move {
            let result = tokio::time::timeout(Duration::from_secs(15), fetch(&provider))
                .await
                .unwrap_or_else(|_| Err(anyhow::anyhow!("额度查询超时，请稍后刷新")));
            let _ = tx.send((generation, result));
        }));
        true
    }
    pub fn finish(&mut self, (generation, result): Reply) -> bool {
        if generation != self.generation {
            return false;
        }
        self.job = None;
        self.snapshot["loading"] = false.into();
        match result {
            Ok(windows) => {
                self.snapshot["windows"] = windows;
                self.snapshot["message"] = "".into();
                self.snapshot["checked_at"] = json!(
                    SystemTime::now()
                        .duration_since(UNIX_EPOCH)
                        .unwrap_or_default()
                        .as_secs()
                );
            }
            Err(error) => self.snapshot["message"] = error.to_string().into(),
        }
        true
    }
}
impl Drop for Monitor {
    fn drop(&mut self) {
        if let Some(job) = self.job.take() {
            job.abort();
        }
    }
}

fn usage_url(provider: &Provider, service: Service) -> String {
    let path = match service {
        Service::Go => "usage",
        Service::Kimi => "usages",
    };
    format!("{}/{path}", provider.base_url.trim_end_matches('/'))
}

async fn fetch(provider: &Provider) -> Result<Value> {
    let service = service(provider).context("该服务暂未提供套餐额度接口")?;
    let key = provider
        .credential()
        .await
        .map_err(|_| anyhow::anyhow!("无法读取额度查询凭据"))?;
    let mut response = provider
        .client
        .get(usage_url(provider, service))
        .bearer_auth(key)
        .timeout(Duration::from_secs(12))
        .send()
        .await
        .map_err(|_| anyhow::anyhow!("无法连接额度接口，请检查网络"))?;
    if !response.status().is_success() {
        bail!(
            "额度查询失败（HTTP {}）。请检查 Key 和 {} 订阅权限；原有数据未更新。",
            response.status().as_u16(),
            service.plan()
        );
    }
    let mut bytes = vec![];
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|_| anyhow::anyhow!("读取额度失败"))?
    {
        bytes.extend(chunk);
        if bytes.len() > 64 * 1024 {
            bail!("额度响应过大");
        }
    }
    let value: Value =
        serde_json::from_slice(&bytes).map_err(|_| anyhow::anyhow!("额度响应不是有效 JSON"))?;
    match service {
        Service::Go => go_windows(&value),
        Service::Kimi => kimi_windows(&value),
    }
}

fn go_windows(value: &Value) -> Result<Value> {
    let mut windows = vec![];
    for (id, label) in [
        ("rolling", "滚动额度"),
        ("weekly", "每周额度"),
        ("monthly", "每月额度"),
    ] {
        let item = &value["usage"][id];
        let percent = item["percent"]
            .as_f64()
            .filter(|v| v.is_finite() && *v >= 0.)
            .context("额度响应缺少有效的已用比例")?;
        let reset = item["resetsAt"]
            .as_str()
            .filter(|s| s.len() <= 64)
            .context("额度响应缺少重置时间")?;
        windows.push(json!({"id":format!("go/{id}"),"label":label,"utilization":percent/100.,"resets_at":reset}));
    }
    Ok(windows.into())
}

fn number(value: Option<&Value>) -> Option<f64> {
    let number = match value? {
        Value::Number(value) => value.as_f64(),
        Value::String(value) => value.parse().ok(),
        _ => None,
    };
    number.filter(|value| value.is_finite() && *value >= 0.)
}

fn reset(item: &Value) -> Value {
    ["reset_time", "resetTime", "reset_at", "resetAt"]
        .iter()
        .find_map(|key| item.get(*key))
        .and_then(Value::as_str)
        .filter(|value| value.len() <= 64)
        .map_or(Value::Null, |value| value.into())
}

fn window(id: &str, label: &str, utilization: f64, item: &Value) -> Value {
    json!({"id":format!("kimi/{id}"),"label":label,"utilization":utilization,"resets_at":reset(item)})
}

fn counted_window(id: &str, label: &str, item: &Value) -> Option<Value> {
    let used = number(item.get("used"))?;
    let limit = number(item.get("limit"))?;
    if limit <= 0. {
        return None;
    }
    Some(window(id, label, used / limit, item))
}

fn ratio_window(id: &str, label: &str, item: Option<&Value>) -> Result<Option<Value>> {
    let Some(item) = item else { return Ok(None) };
    let ratio = number(item.get("used_ratio").or_else(|| item.get("usedRatio")))
        .with_context(|| format!("Kimi 额度响应的 {id} 缺少有效的已用比例"))?;
    Ok(Some(window(id, label, ratio, item)))
}

fn aggregate<'a>(value: Option<&'a Value>, names: &[&str]) -> Option<&'a Value> {
    names.iter().find_map(|name| value?.get(*name))
}

fn five_hour_count(value: &Value) -> Option<Value> {
    value.get("limits")?.as_array()?.iter().find_map(|item| {
        let duration = number(item.get("window")?.get("duration"))?;
        let unit = item["window"]["timeUnit"].as_str()?.to_ascii_uppercase();
        let is_five_hours = (duration == 300. && unit.contains("MINUTE"))
            || (duration == 5. && unit.contains("HOUR"));
        is_five_hours
            .then(|| counted_window("five_hour", "5 小时额度", item.get("detail")?))
            .flatten()
    })
}

fn kimi_windows(value: &Value) -> Result<Value> {
    // Current API keys return these fields at the root; older OAuth responses wrap
    // the same quota object in data.quota. Do not confuse this with Open Platform balance.
    let value = value.pointer("/data/quota").unwrap_or(value);
    let usages = value.get("usages");
    let five_hour = match five_hour_count(value) {
        Some(window) => Some(window),
        None => ratio_window(
            "five_hour",
            "5 小时额度",
            aggregate(usages, &["limit_5h", "limit5h"]),
        )?,
    };
    // Legacy plans expose weekly counts here. Their limit_7d ratio has independently
    // been observed stuck at zero while these enforced counters advance.
    let weekly = match value
        .get("usage")
        .and_then(|usage| counted_window("weekly", "每周额度", usage))
    {
        Some(window) => Some(window),
        None => ratio_window(
            "weekly",
            "每周额度",
            aggregate(usages, &["limit_7d", "limit7d"]),
        )?,
    };
    let monthly_total = ratio_window(
        "monthly_total",
        "每月 · 共享额度",
        aggregate(usages, &["limit_month_total", "month_total", "monthTotal"]),
    )?;
    let monthly_code = ratio_window(
        "monthly_code",
        "每月 · Code 额度",
        aggregate(usages, &["limit_month_code", "month_code", "monthCode"]),
    )?;
    let windows: Vec<Value> = [five_hour, weekly, monthly_total, monthly_code]
        .into_iter()
        .flatten()
        .collect();
    if windows.is_empty() {
        bail!("Kimi 额度响应没有可识别的套餐窗口")
    }
    Ok(windows.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn go_percentages_are_not_remaining_balance() {
        let mut value = json!({"usage":{}});
        for id in ["rolling", "weekly", "monthly"] {
            value["usage"][id] = json!({"percent":23.5,"resetsAt":"2026-10-10T00:00:00.000Z"});
        }
        assert_eq!(go_windows(&value).unwrap()[0]["utilization"], 0.235);
        value["usage"]["rolling"]["percent"] = json!(-1);
        assert!(go_windows(&value).is_err());
    }

    #[test]
    fn kimi_prefers_enforced_counts_over_stale_ratios() {
        let value = json!({
            "usage":{"limit":"100","used":"29","remaining":"71","resetTime":"2026-10-02T12:58:51.471957Z"},
            "limits":[{"window":{"duration":300,"timeUnit":"TIME_UNIT_MINUTE"},"detail":{"limit":"100","used":"88","remaining":"12","resetTime":"2026-10-01T01:58:51.471957Z"}}],
            "usages":{
                "limit_5h":{"used_ratio":0,"reset_time":"2026-10-01T01:58:50Z"},
                "limit_7d":{"used_ratio":0,"reset_time":"2026-10-02T12:58:50Z"}
            }
        });
        let windows = kimi_windows(&value).unwrap();
        assert_eq!(windows.as_array().unwrap().len(), 2);
        assert_eq!(windows[0]["utilization"], 0.88);
        assert_eq!(windows[1]["utilization"], 0.29);
        assert_eq!(windows[0]["resets_at"], "2026-10-01T01:58:51.471957Z");
    }

    #[test]
    fn kimi_reads_new_monthly_plan_without_inventing_a_week() {
        let value = json!({
            "limits":[{"window":{"duration":300,"timeUnit":"TIME_UNIT_MINUTE"},"detail":{"limit":"100","used":"100","resetTime":"2026-09-18T18:33:41.100062Z"}}],
            "usages":{
                "limit_5h":{"used_ratio":0,"reset_time":"2026-09-18T18:33:40Z"},
                "limit_month_total":{"used_ratio":0.0795,"reset_time":"2026-10-22T00:00:00Z"},
                "limit_month_code":{"used_ratio":0,"reset_time":"2026-10-22T00:00:00Z"}
            }
        });
        let windows = kimi_windows(&value).unwrap();
        assert_eq!(windows.as_array().unwrap().len(), 3);
        assert_eq!(windows[0]["utilization"], 1.);
        assert_eq!(windows[1]["id"], "kimi/monthly_total");
        assert_eq!(windows[1]["utilization"], 0.0795);
        assert_eq!(windows[2]["id"], "kimi/monthly_code");
    }

    #[test]
    fn kimi_accepts_ratio_only_and_wrapped_legacy_payloads() {
        let ratio_only = json!({"usages":{
            "limit_5h":{"used_ratio":0.235,"reset_time":"2026-10-10T00:00:00Z"},
            "limit_7d":{"used_ratio":0.5,"reset_time":"2026-10-11T00:00:00Z"}
        }});
        let windows = kimi_windows(&ratio_only).unwrap();
        assert_eq!(windows[0]["utilization"], 0.235);
        assert_eq!(windows[1]["utilization"], 0.5);
        let wrapped = json!({"code":0,"data":{"kind":"ok","quota":{"usages":{
            "limit5h":{"usedRatio":0.4,"resetAt":"2026-10-10T00:00:00Z"},
            "limit7d":{"usedRatio":0.6,"resetAt":"2026-10-11T00:00:00Z"}
        }}}});
        let windows = kimi_windows(&wrapped).unwrap();
        assert_eq!(windows[0]["utilization"], 0.4);
        assert_eq!(windows[1]["utilization"], 0.6);
    }

    #[test]
    fn kimi_invalid_or_missing_usage_never_looks_like_zero_balance() {
        assert!(kimi_windows(&json!({"usages":{"limit_5h":{"used_ratio":-1}}})).is_err());
        assert!(kimi_windows(&json!({"usages":{"limit_5h":{"used_ratio":null}}})).is_err());
        assert!(kimi_windows(&json!({"limits":[]})).is_err());
    }

    #[test]
    fn kimi_uses_the_configured_regional_coding_endpoint() {
        for base in [
            "https://api.kimi.com/coding/v1",
            "https://api.kimi.ai/coding/v1/",
        ] {
            let mut provider =
                Provider::new("secret".into(), base.into(), "kimi-for-coding".into()).unwrap();
            provider.kind = ProviderKind::KimiCode;
            assert_eq!(
                usage_url(&provider, Service::Kimi),
                format!("{}/usages", base.trim_end_matches('/'))
            );
        }
    }
}
