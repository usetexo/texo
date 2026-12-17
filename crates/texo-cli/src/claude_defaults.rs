//!
//!
//! Claude settings include `effortLevel: "high"` and `modelSettings."claude-opus-5".effortLevel: "xhigh"`.
//!
//!
//!
//!

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

const FILE: &str = ".claude-defaults.json";

#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Defaults {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub ultracode: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
}

impl Defaults {
    pub fn is_empty(&self) -> bool {
        self.model.is_none() && self.effort.is_none() && self.mode.is_none()
    }
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct Entry {
    fingerprint: String,
    #[serde(flatten)]
    defaults: Defaults,
}

///
pub fn fingerprint(config_dir: &Path, cwd: &Path, version: Option<&str>) -> String {
    let managed = if cfg!(target_os = "macos") {
        PathBuf::from("/Library/Application Support/ClaudeCode/managed-settings.json")
    } else {
        PathBuf::from("/etc/claude-code/managed-settings.json")
    };
    let files = [
        config_dir.join("settings.json"),
        cwd.join(".claude").join("settings.json"),
        cwd.join(".claude").join("settings.local.json"),
        managed,
    ];
    let mut out = version.unwrap_or("?").to_string();
    for file in files {
        out.push('|');
        match std::fs::metadata(&file) {
            Ok(meta) => {
                let mtime = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_nanos())
                    .unwrap_or(0);
                out.push_str(&format!("{}:{mtime}", meta.len()));
            }
            Err(_) => out.push('-'),
        }
    }
    out
}

async fn load_all(agents: &Path) -> std::collections::BTreeMap<String, Entry> {
    match tokio::fs::read(agents.join(FILE)).await {
        Ok(raw) => serde_json::from_slice(&raw).unwrap_or_default(),
        Err(_) => Default::default(),
    }
}

pub async fn cached(agents: &Path, cwd: &Path, fingerprint: &str) -> Option<Defaults> {
    let mut all = load_all(agents).await;
    let entry = all.remove(&cwd.display().to_string())?;
    (entry.fingerprint == fingerprint && !entry.defaults.is_empty()).then_some(entry.defaults)
}

pub async fn remember(agents: &Path, cwd: &Path, fingerprint: &str, defaults: &Defaults) {
    if defaults.is_empty() {
        return;
    }
    let mut all = load_all(agents).await;
    all.insert(
        cwd.display().to_string(),
        Entry { fingerprint: fingerprint.to_string(), defaults: defaults.clone() },
    );
    let write = async {
        tokio::fs::create_dir_all(agents).await?;
        let tmp = agents.join(format!("{FILE}.{}.tmp", std::process::id()));
        tokio::fs::write(&tmp, serde_json::to_vec_pretty(&all)?).await?;
        tokio::fs::rename(&tmp, agents.join(FILE)).await?;
        anyhow::Ok(())
    };
    if let Err(error) = write.await {
        tracing::debug!(error = %format!("{error:#}"), "Failed to save Claude defaults; will query again at next startup");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn a_changed_fingerprint_throws_the_old_answer_away() {
        let agents = tempfile::tempdir().unwrap();
        let cwd = Path::new("/w");
        let d = Defaults {
            model: Some("claude-opus-5-5[1m]".into()),
            effort: Some("medium".into()),
            ultracode: false,
            mode: Some("auto".into()),
        };
        remember(agents.path(), cwd, "v1|a", &d).await;
        assert_eq!(cached(agents.path(), cwd, "v1|a").await, Some(d.clone()));
        assert_eq!(cached(agents.path(), cwd, "v2|a").await, None, "claude 升级或设置改过就作废");
        assert_eq!(cached(agents.path(), Path::new("/other"), "v1|a").await, None, "按目录分开记");
    }

    #[test]
    fn touching_the_project_settings_changes_the_fingerprint() {
        let config = tempfile::tempdir().unwrap();
        let cwd = tempfile::tempdir().unwrap();
        let before = fingerprint(config.path(), cwd.path(), Some("2.1.280"));
        std::fs::create_dir_all(cwd.path().join(".claude")).unwrap();
        std::fs::write(cwd.path().join(".claude/settings.local.json"), "{}").unwrap();
        assert_ne!(before, fingerprint(config.path(), cwd.path(), Some("2.1.280")));
        assert_ne!(
            fingerprint(config.path(), cwd.path(), Some("2.1.280")),
            fingerprint(config.path(), cwd.path(), Some("2.1.281"))
        );
    }
}
