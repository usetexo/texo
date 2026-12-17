//!

use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::model_memory::{
    RankedEntry, finalize_and_cap, load_entries, next_stamp, preferred, save_entries,
};

const FILE: &str = ".mode-memory.json";

#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Entry {
    pub agent: String,
    pub mode: String,
    #[serde(default)]
    pub uses: u64,
    #[serde(default)]
    pub last_used: u64,
}

impl RankedEntry for Entry {
    fn agent(&self) -> &str { &self.agent }
    fn key_non_empty(&self) -> bool { !self.mode.trim().is_empty() }
    fn uses(&self) -> u64 { self.uses }
    fn last_used(&self) -> u64 { self.last_used }
}

pub async fn remember(agents: &Path, agent: &str, mode: &str) {
    if mode.trim().is_empty() {
        return;
    }
    let mut all: Vec<Entry> = load_entries(agents, FILE).await;
    let stamp = next_stamp(&all, agent);
    match all.iter_mut().find(|e| e.agent == agent && e.mode == mode) {
        Some(entry) => {
            entry.uses += 1;
            entry.last_used = stamp;
        }
        None => all.push(Entry {
            agent: agent.to_string(),
            mode: mode.to_string(),
            uses: 1,
            last_used: stamp,
        }),
    }
    finalize_and_cap(&mut all);
    save_entries(agents, FILE, &all, "Cannot save the panel permission mode; new panels will use the provider default").await;
}

pub async fn recalled(agents: &Path, agent: &str) -> Option<String> {
    preferred(load_entries::<Entry>(agents, FILE).await, agent).map(|e| e.mode)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn the_most_used_mode_comes_back() {
        let agents = tempfile::tempdir().unwrap();
        remember(agents.path(), "codex", "auto").await;
        remember(agents.path(), "codex", "auto").await;
        remember(agents.path(), "codex", "read-only").await;
        let entry: Entry = preferred(load_entries(agents.path(), FILE).await, "codex").unwrap();
        assert_eq!(entry.mode, "auto");
        assert_eq!(entry.uses, 2);
        assert_eq!(recalled(agents.path(), "codex").await.as_deref(), Some("auto"));
    }

    #[tokio::test]
    async fn a_tie_goes_to_the_more_recent_pick() {
        let agents = tempfile::tempdir().unwrap();
        remember(agents.path(), "claude", "plan").await;
        remember(agents.path(), "claude", "acceptEdits").await;
        assert_eq!(recalled(agents.path(), "claude").await.as_deref(), Some("acceptEdits"));
        remember(agents.path(), "claude", "plan").await;
        assert_eq!(recalled(agents.path(), "claude").await.as_deref(), Some("plan"));
    }

    #[tokio::test]
    async fn each_agent_keeps_its_own_entries() {
        let agents = tempfile::tempdir().unwrap();
        remember(agents.path(), "claude", "bypassPermissions").await;
        remember(agents.path(), "codex", "full-access").await;
        assert_eq!(recalled(agents.path(), "claude").await.as_deref(), Some("bypassPermissions"));
        assert_eq!(recalled(agents.path(), "codex").await.as_deref(), Some("full-access"));
        assert!(recalled(agents.path(), "antigravity").await.is_none());
    }

    #[tokio::test]
    async fn empty_mode_is_ignored() {
        let agents = tempfile::tempdir().unwrap();
        assert!(recalled(agents.path(), "claude").await.is_none());
        remember(agents.path(), "claude", "   ").await;
        assert!(recalled(agents.path(), "claude").await.is_none());
    }
}
