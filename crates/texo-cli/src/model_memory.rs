//!
//!
//!
//!
//!
//!

use std::collections::BTreeMap;
use std::path::Path;

use serde::{Deserialize, Serialize};
use serde::de::DeserializeOwned;

const FILE: &str = ".model-memory.json";

const PER_AGENT_LIMIT: usize = 8;

pub(crate) trait RankedEntry {
    fn agent(&self) -> &str;
    fn key_non_empty(&self) -> bool;
    fn uses(&self) -> u64;
    fn last_used(&self) -> u64;
}

#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub agent: String,
    pub model: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reasoning_effort: Option<String>,
    #[serde(default)]
    pub uses: u64,
    #[serde(default)]
    pub last_used: u64,
}

impl RankedEntry for Entry {
    fn agent(&self) -> &str { &self.agent }
    fn key_non_empty(&self) -> bool { !self.model.trim().is_empty() }
    fn uses(&self) -> u64 { self.uses }
    fn last_used(&self) -> u64 { self.last_used }
}

fn now() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

pub(crate) fn next_stamp<T: RankedEntry>(all: &[T], agent: &str) -> u64 {
    let max_seen = all
        .iter()
        .filter(|e| e.agent() == agent)
        .map(RankedEntry::last_used)
        .max()
        .unwrap_or(0);
    now().max(max_seen.saturating_add(1))
}

pub(crate) async fn load_entries<T: DeserializeOwned>(agents: &Path, file: &str) -> Vec<T> {
    match tokio::fs::read(agents.join(file)).await {
        Ok(raw) => serde_json::from_slice(&raw).unwrap_or_default(),
        Err(_) => Vec::new(),
    }
}

pub(crate) fn codex_version(id: &str) -> Option<((u32, &str), u32)> {
    let (version, name) = id.strip_prefix("gpt-")?.split_once('-')?;
    if !name.split('-').all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_lowercase())) {
        return None;
    }
    let (major, minor) = version.split_once('.').unwrap_or((version, "0"));
    if !major.bytes().chain(minor.bytes()).all(|b| b.is_ascii_digit()) {
        return None;
    }
    Some(((major.parse().ok()?, name), minor.parse().ok()?))
}

fn merge_codex_series(entries: Vec<Entry>) -> Vec<Entry> {
    let mut merged: Vec<Entry> = Vec::with_capacity(entries.len());
    for entry in entries {
        if entry.agent == "codex"
            && let Some((series, _)) = codex_version(&entry.model)
            && let Some(prev) = merged.iter_mut().find(|other| {
                other.agent == "codex" && codex_version(&other.model).is_some_and(|(key, _)| key == series)
            })
        {
            let count = prev.uses.saturating_add(entry.uses);
            if entry.last_used > prev.last_used {
                *prev = entry;
            }
            prev.uses = count;
        } else {
            merged.push(entry);
        }
    }
    merged
}

pub async fn remember(agents: &Path, agent: &str, model: &str, effort: Option<&str>) {
    if model.trim().is_empty() {
        return;
    }
    let mut all: Vec<Entry> = load_entries(agents, FILE).await;
    let stamp = next_stamp(&all, agent);
    match all.iter_mut().find(|e| e.agent == agent && e.model == model) {
        Some(entry) => {
            entry.uses = entry.uses.saturating_add(1);
            entry.last_used = stamp;
            entry.reasoning_effort = effort.map(str::to_string);
        }
        None => all.push(Entry {
            agent: agent.to_string(),
            model: model.to_string(),
            reasoning_effort: effort.map(str::to_string),
            uses: 1,
            last_used: stamp,
        }),
    }
    if agent == "codex" {
        all = merge_codex_series(all);
    }
    finalize_and_cap(&mut all);
    save_entries(agents, FILE, &all, "Cannot save the panel model selection; new panels will use the provider default").await;
}

pub async fn recalled(agents: &Path, agent: &str) -> Option<Entry> {
    let all = load_entries(agents, FILE).await;
    preferred(if agent == "codex" { merge_codex_series(all) } else { all }, agent)
}

pub(crate) fn preferred<T: RankedEntry>(entries: Vec<T>, agent: &str) -> Option<T> {
    entries
        .into_iter()
        .filter(|e| e.agent() == agent && e.key_non_empty())
        .max_by_key(|e| (e.uses(), e.last_used()))
}

pub(crate) fn finalize_and_cap<T: RankedEntry>(all: &mut Vec<T>) {
    all.sort_by(|a, b| b.uses().cmp(&a.uses()).then(b.last_used().cmp(&a.last_used())));
    cap_per_agent(all);
}

fn cap_per_agent<T: RankedEntry>(all: &mut Vec<T>) {
    let mut seen: BTreeMap<String, usize> = BTreeMap::new();
    all.retain(|entry| {
        let count = seen.entry(entry.agent().to_string()).or_default();
        *count += 1;
        *count <= PER_AGENT_LIMIT
    });
}

pub(crate) async fn save_entries<T: Serialize>(agents: &Path, file: &str, all: &[T], warning: &str) {
    let write = async {
        tokio::fs::create_dir_all(agents).await?;
        let tmp = agents.join(format!("{file}.{}.tmp", std::process::id()));
        tokio::fs::write(&tmp, serde_json::to_vec_pretty(all)?).await?;
        tokio::fs::rename(&tmp, agents.join(file)).await?;
        anyhow::Ok(())
    };
    if let Err(error) = write.await {
        tracing::debug!(error = %format!("{error:#}"), "{warning}");
    }
}

#[cfg(test)]
async fn load_all(agents: &Path) -> Vec<Entry> {
    load_entries(agents, FILE).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn returning_to_a_model_updates_its_count_and_effort() {
        let agents = tempfile::tempdir().unwrap();
        remember(agents.path(), "opencode", "p/a", Some("high")).await;
        remember(agents.path(), "opencode", "p/b", None).await;
        remember(agents.path(), "opencode", "p/a", Some("high")).await;
        let recalled = recalled(agents.path(), "opencode").await.unwrap();
        assert_eq!(recalled.model, "p/a");
        assert_eq!(recalled.uses, 2);
        assert_eq!(recalled.reasoning_effort.as_deref(), Some("high"));
    }

    #[tokio::test]
    async fn latest_pick_wins_even_with_a_frequency_sorted_legacy_file() {
        let agents = tempfile::tempdir().unwrap();
        tokio::fs::write(agents.path().join(FILE), br#"[
            {"agent":"codex","model":"gpt-6.2-astra","reasoning_effort":"high","uses":500,"last_used":1},
            {"agent":"codex","model":"gpt-6.3-astra","reasoning_effort":"medium","uses":1,"last_used":2}
        ]"#).await.unwrap();
        let pick = recalled(agents.path(), "codex").await.unwrap();
        assert_eq!(pick.model, "gpt-6.3-astra");
        assert_eq!(pick.reasoning_effort.as_deref(), Some("medium"));
        assert_eq!(pick.uses, 501);
        assert_eq!(load_all(agents.path()).await.len(), 2, "读取不改写旧文件");
    }

    #[tokio::test]
    async fn other_series_and_providers_still_use_frequency() {
        let agents = tempfile::tempdir().unwrap();
        for agent in ["codex", "opencode"] {
            for _ in 0..2 {
                remember(agents.path(), agent, "gpt-6.2-astra", Some("high")).await;
            }
            let other = if agent == "codex" { "gpt-6.3-astra-mini" } else { "gpt-6.3-astra" };
            remember(agents.path(), agent, other, Some("low")).await;
            let pick = recalled(agents.path(), agent).await.unwrap();
            assert_eq!(pick.model, "gpt-6.2-astra");
            assert_eq!(pick.uses, 2);
        }
    }

    #[tokio::test]
    async fn a_tie_goes_to_the_more_recent_pick() {
        let agents = tempfile::tempdir().unwrap();
        remember(agents.path(), "opencode", "p/a", None).await;
        remember(agents.path(), "opencode", "p/b", None).await;
        assert_eq!(recalled(agents.path(), "opencode").await.unwrap().model, "p/b");
        remember(agents.path(), "opencode", "p/a", None).await;
        assert_eq!(recalled(agents.path(), "opencode").await.unwrap().model, "p/a");
    }

    #[tokio::test]
    async fn an_effort_only_pick_updates_the_same_entry() {
        let agents = tempfile::tempdir().unwrap();
        remember(agents.path(), "opencode", "p/a", None).await;
        remember(agents.path(), "opencode", "p/a", Some("medium")).await;
        let recalled = recalled(agents.path(), "opencode").await.unwrap();
        assert_eq!(recalled.uses, 2, "两次都是人点的");
        assert_eq!(recalled.reasoning_effort.as_deref(), Some("medium"));
    }

    #[tokio::test]
    async fn each_agent_keeps_its_own_entries() {
        let agents = tempfile::tempdir().unwrap();
        remember(agents.path(), "opencode", "p/a", None).await;
        remember(agents.path(), "claude", "claude-opus-5-5", None).await;
        assert_eq!(recalled(agents.path(), "opencode").await.unwrap().model, "p/a");
        assert_eq!(
            recalled(agents.path(), "claude").await.unwrap().model,
            "claude-opus-5-5"
        );
        assert!(recalled(agents.path(), "codex").await.is_none());
    }

    #[tokio::test]
    async fn a_full_history_keeps_the_new_version_and_its_effort() {
        let agents = tempfile::tempdir().unwrap();
        for _ in 0..3 {
            remember(agents.path(), "codex", "gpt-6.2-astra", Some("high")).await;
        }
        for index in 1..PER_AGENT_LIMIT {
            for _ in 0..2 {
                remember(agents.path(), "codex", &format!("other-{index}"), None).await;
            }
        }
        remember(agents.path(), "codex", "gpt-6.3-astra", Some("low")).await;
        let pick = recalled(agents.path(), "codex").await.unwrap();
        assert_eq!(pick.model, "gpt-6.3-astra");
        assert_eq!(pick.reasoning_effort.as_deref(), Some("low"));
        assert_eq!(pick.uses, 4);
        assert_eq!(load_all(agents.path()).await.len(), PER_AGENT_LIMIT);
    }

    #[tokio::test]
    async fn the_list_is_capped_per_agent() {
        let agents = tempfile::tempdir().unwrap();
        remember(agents.path(), "claude", "claude-opus-5-5", None).await;
        for index in 0..PER_AGENT_LIMIT + 1 {
            remember(agents.path(), "codex", &format!("gpt-{index}"), None).await;
        }
        let all = load_all(agents.path()).await;
        assert_eq!(all.iter().filter(|e| e.agent == "codex").count(), PER_AGENT_LIMIT);
        assert!(all.iter().any(|e| e.agent == "codex" && e.model == "gpt-8"), "丢的是用得最少的那条");
        assert_eq!(
            all.iter().filter(|e| e.agent == "claude").count(),
            1,
            "别家一条都不能少"
        );
    }

    #[tokio::test]
    async fn no_file_means_no_default() {
        let agents = tempfile::tempdir().unwrap();
        assert!(recalled(agents.path(), "opencode").await.is_none());
        remember(agents.path(), "opencode", "   ", None).await;
        assert!(recalled(agents.path(), "opencode").await.is_none(), "空 id 不记");
    }
}
