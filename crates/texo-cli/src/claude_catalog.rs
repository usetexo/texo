//!
//!
//!
//!
//!
//!
//!
//!

use std::path::Path;

use serde_json::Value;

#[derive(Debug, Default, Clone, PartialEq)]
pub struct Model {
    pub id: String,
    pub name: String,
    pub blurb: String,
    pub efforts: Vec<String>,
    pub default_effort: Option<String>,
    pub images: bool,
    pub primary: bool,
}

pub fn load(config_dir: &Path, claude_version: Option<&str>) -> Vec<Model> {
    let Some(value) = newest(&config_dir.join("cache").join("model-catalog")) else {
        return Vec::new();
    };
    parse(&value, claude_version)
}

///
fn newest(dir: &Path) -> Option<Value> {
    let mut best: Option<(i64, bool, Value)> = None;
    for entry in std::fs::read_dir(dir).ok()?.flatten() {
        if entry.path().extension().is_none_or(|ext| ext != "json") {
            continue;
        }
        let Ok(raw) = std::fs::read(entry.path()) else { continue };
        let Ok(value) = serde_json::from_slice::<Value>(&raw) else { continue };
        let prefer_cc = match value.pointer("/catalog/surface").and_then(Value::as_str) {
            Some("cc") => true,
            Some("ccd") => false,
            _ => continue,
        };
        let fetched = value.get("fetchedAt").and_then(Value::as_i64).unwrap_or(0);
        let fresh = best.as_ref().is_none_or(|(seen, cc, _)| (fetched, prefer_cc) > (*seen, *cc));
        if fresh {
            best = Some((fetched, prefer_cc, value));
        }
    }
    best.map(|(_, _, value)| value)
}

fn parse(value: &Value, claude_version: Option<&str>) -> Vec<Model> {
    let raw = value
        .pointer("/catalog/config/models")
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or_default();
    let mut models: Vec<Model> = raw
        .iter()
        .filter(|m| runnable_here(m, claude_version))
        .filter_map(model)
        .collect();
    models.sort_by_key(|m| !m.primary);
    models
}

fn runnable_here(model: &Value, claude_version: Option<&str>) -> bool {
    let Some(needs) = model.get("min_claude_code_version").and_then(Value::as_str) else {
        return true;
    };
    let Some(have) = claude_version else { return true };
    semver(have) >= semver(needs)
}

fn semver(text: &str) -> Vec<u32> {
    text.split('.').map(|part| part.trim().parse::<u32>().unwrap_or(0)).collect()
}

fn model(raw: &Value) -> Option<Model> {
    let id = raw.get("id").and_then(Value::as_str)?.to_string();
    let name = raw.get("name").and_then(Value::as_str).unwrap_or(&id).to_string();
    let blurb = raw
        .get("description")
        .and_then(Value::as_str)
        .or_else(|| raw.pointer("/notice/text").and_then(Value::as_str))
        .unwrap_or_default()
        .to_string();
    let ladder = raw.pointer("/thinking/effort_options").and_then(Value::as_array);
    let efforts: Vec<String> = ladder
        .map(|options| {
            options.iter().filter_map(|o| o.get("id").and_then(Value::as_str)).map(str::to_string).collect()
        })
        .unwrap_or_default();
    let default_effort = ladder.and_then(|options| {
        options
            .iter()
            .find(|o| o.pointer("/badge/message").and_then(Value::as_str) == Some("Default"))
            .and_then(|o| o.get("id").and_then(Value::as_str))
            .map(str::to_string)
    });
    Some(Model {
        id,
        name,
        blurb,
        efforts,
        default_effort,
        images: raw.pointer("/capabilities/mm_images").and_then(Value::as_bool).unwrap_or(false),
        primary: raw.get("section").and_then(Value::as_str) == Some("main"),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn cache(surface: &str, fetched: i64) -> Value {
        json!({
            "version": 2,
            "fetchedAt": fetched,
            "catalog": { "surface": surface, "config": { "id": surface, "models": [
                {
                    "id": "claude-opus-5-5", "name": "Opus 5.5", "section": "main",
                    "description": "Most capable for ambitious work",
                    "capabilities": { "mm_images": true },
                    "thinking": { "effort_options": [
                        { "id": "low", "name": "Low" },
                        { "id": "medium", "name": "Medium", "badge": { "message": "Default" } },
                        { "id": "high", "name": "High" },
                        { "id": "xhigh", "name": "Extra" },
                        { "id": "max", "name": "Max" }
                    ] },
                    "min_claude_code_version": "2.1.280"
                },
                {
                    "id": "claude-haiku-4-5-20251001", "name": "Haiku 4.5", "section": "main",
                    "description": "Fastest", "capabilities": { "mm_images": true }
                },
                {
                    "id": "claude-opus-5", "name": "Opus 5", "section": "overflow",
                    "notice": { "text": "Opus draws down usage faster than Sonnet" },
                    "capabilities": { "mm_images": true },
                    "thinking": { "effort_options": [
                        { "id": "low", "name": "Low" },
                        { "id": "high", "name": "High", "badge": { "message": "Default" } }
                    ] }
                }
            ] } }
        })
    }

    #[test]
    fn reads_names_ladders_and_defaults() {
        let models = parse(&cache("cc", 1), Some("2.1.280"));
        assert_eq!(models.len(), 3);
        assert_eq!(models[0].id, "claude-opus-5-5");
        assert_eq!(models[0].name, "Opus 5.5");
        assert_eq!(models[0].default_effort.as_deref(), Some("medium"), "默认那一档按徽标认");
        assert_eq!(models[0].efforts, ["low", "medium", "high", "xhigh", "max"]);
        assert!(models[0].primary && models[0].images);
    }

    #[test]
    fn model_without_thinking_has_no_ladder() {
        let models = parse(&cache("cc", 1), Some("2.1.280"));
        let haiku = models.iter().find(|m| m.id.starts_with("claude-haiku")).unwrap();
        assert!(haiku.efforts.is_empty(), "Haiku 不吃强度，档位就该是空的");
        assert!(haiku.default_effort.is_none());
    }

    #[test]
    fn overflow_goes_last_and_falls_back_to_notice() {
        let models = parse(&cache("cc", 1), Some("2.1.280"));
        let last = models.last().unwrap();
        assert_eq!(last.id, "claude-opus-5", "overflow 排在 main 后面");
        assert!(!last.primary);
        assert_eq!(last.blurb, "Opus draws down usage faster than Sonnet", "没 description 就用 notice");
        assert_eq!(last.efforts, ["low", "high"], "它自己那副档位，不是公用的五档");
    }

    #[test]
    fn hides_models_this_claude_is_too_old_for() {
        let models = parse(&cache("cc", 1), Some("2.1.279"));
        assert!(!models.iter().any(|m| m.id == "claude-opus-5-5"), "差一个补丁号也不列");
        assert_eq!(models.len(), 2);
    }

    #[test]
    fn unknown_local_version_lists_everything() {
        let models = parse(&cache("cc", 1), None);
        assert_eq!(models.len(), 3, "抽不到本机版本时不替它做判断");
    }

    #[test]
    fn picks_the_newest_catalog_and_falls_back_to_ccd() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("cache").join("model-catalog");
        std::fs::create_dir_all(&dir).unwrap();
        let mut older_cc = cache("cc", 10);
        older_cc["catalog"]["config"]["models"][0]["name"] = json!("Opus 5.5（旧）");
        std::fs::write(dir.join("old-cc.json"), serde_json::to_vec(&older_cc).unwrap()).unwrap();
        let mut desktop = cache("ccd", 99);
        desktop["catalog"]["config"]["models"][0]["name"] = json!("Opus 5.5（桌面）");
        std::fs::write(dir.join("tok-x-ccd.json"), serde_json::to_vec(&desktop).unwrap()).unwrap();
        std::fs::write(dir.join("published-floor.json"), br#"{"version":1,"sources":{}}"#).unwrap();
        std::fs::write(dir.join("notes.txt"), b"not json").unwrap();

        let models = load(temp.path(), Some("2.1.280"));
        assert_eq!(models[0].name, "Opus 5.5（桌面）", "只认 cc 的话这里会退回写死的旧表");
    }

    #[test]
    fn ccd_only_machine_still_lists_models() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("cache").join("model-catalog");
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("tok-x-ccd.json"), serde_json::to_vec(&cache("ccd", 5)).unwrap()).unwrap();

        let models = load(temp.path(), Some("2.1.280"));
        assert_eq!(models[0].id, "claude-opus-5-5");
        assert!(
            models.iter().any(|m| m.id == "claude-haiku-4-5-20251001"),
            "写死那张表里没有 haiku —— 列出来才说明真的读了目录"
        );
    }

    #[test]
    fn cc_wins_when_both_are_equally_fresh() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().join("cache").join("model-catalog");
        std::fs::create_dir_all(&dir).unwrap();
        let mut cc = cache("cc", 7);
        cc["catalog"]["config"]["models"][0]["name"] = json!("Opus 5.5（cc）");
        std::fs::write(dir.join("a-cc.json"), serde_json::to_vec(&cc).unwrap()).unwrap();
        let mut ccd = cache("ccd", 7);
        ccd["catalog"]["config"]["models"][0]["name"] = json!("Opus 5.5（ccd）");
        std::fs::write(dir.join("b-ccd.json"), serde_json::to_vec(&ccd).unwrap()).unwrap();

        let models = load(temp.path(), Some("2.1.280"));
        assert_eq!(models[0].name, "Opus 5.5（cc）");
    }

    #[test]
    fn missing_cache_is_empty_not_a_panic() {
        let temp = tempfile::tempdir().unwrap();
        assert!(load(temp.path(), Some("2.1.280")).is_empty());
    }
}
