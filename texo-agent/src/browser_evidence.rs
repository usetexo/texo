//! Navigation/source chronology, not a claim about the bytes loaded by a server.
//! Kept only for the current host; reconnects deliberately discard baselines.
use crate::artifact_evidence::{Observation, Snapshot};
use serde_json::{Value, json};
use std::collections::HashMap;

#[derive(Clone)]
struct Baseline {
    revision: u64,
    inputs: Snapshot,
    url: Option<String>,
}

#[derive(Default)]
pub struct Tracker {
    pub revision: u64,
    pages: HashMap<String, Baseline>,
}

impl Tracker {
    pub fn changed(&mut self) {
        self.revision = self.revision.saturating_add(1);
    }

    pub fn inputs(&self, tab: &str) -> Vec<String> {
        self.pages
            .get(tab)
            .map(|p| p.inputs.keys().cloned().collect())
            .unwrap_or_default()
    }

    pub fn annotate(&mut self, started: u64, args: &Value, result: &mut Value) {
        let navigation = matches!(args["action"].as_str(), Some("open" | "new_tab"));
        let Some(tab) = result["tab_id"]
            .as_str()
            .or_else(|| args["tab_id"].as_str())
            .map(str::to_owned)
        else {
            return;
        };
        if args["action"] == "close_tab" {
            if let Some(closed) = args["tab_id"].as_str() {
                self.pages.remove(closed);
            }
            return;
        }
        if result["ok"] != true {
            // A failed/uncertain navigation cannot leave the old baseline authoritative.
            if navigation {
                self.pages.remove(&tab);
            }
            return;
        }
        if let Some(tabs) = result["tabs"].as_array() {
            self.pages
                .retain(|id, _| tabs.iter().any(|t| t["id"].as_str() == Some(id.as_str())));
        }
        if !matches!(
            args["action"].as_str(),
            Some("open" | "new_tab" | "observe" | "configure" | "act" | "evaluate")
        ) {
            return;
        }
        let url = result["url"]
            .as_str()
            .or_else(|| {
                result["tabs"]
                    .as_array()
                    .and_then(|tabs| tabs.iter().find(|t| t["id"] == tab))
                    .and_then(|tab| tab["url"].as_str())
            })
            .map(str::to_owned);
        if self
            .pages
            .get(&tab)
            .is_some_and(|p| p.url.is_some() && url != p.url)
        {
            self.pages.remove(&tab);
        }
        let endpoints = result
            .get("artifact_observation")
            .cloned()
            .and_then(|v| serde_json::from_value::<Observation>(v).ok());
        let changed_during_probe = started != self.revision
            || endpoints.as_ref().is_some_and(|o| {
                o.before
                    .keys()
                    .chain(o.after.keys())
                    .any(|p| o.stable_hash(p).is_err())
            });
        if navigation {
            self.pages.remove(&tab);
            if !changed_during_probe {
                self.pages.insert(
                    tab.clone(),
                    Baseline {
                        revision: started,
                        inputs: endpoints
                            .as_ref()
                            .map(|o| o.after.clone())
                            .unwrap_or_default(),
                        url,
                    },
                );
            }
        }
        let baseline = self.pages.get(&tab);
        let changed_inputs: Vec<_> = baseline
            .into_iter()
            .flat_map(|p| p.inputs.iter())
            .filter(|(path, before)| {
                endpoints.as_ref().and_then(|o| o.after.get(*path)) != Some(*before)
            })
            .map(|(path, _)| path.clone())
            .collect();
        let status = if changed_during_probe {
            "changed_during_observation"
        } else if !changed_inputs.is_empty() {
            "declared_inputs_changed_since_navigation"
        } else if baseline.is_some_and(|p| p.inputs.is_empty() && p.revision != self.revision) {
            "workspace_changed_since_navigation"
        } else if baseline.is_some() {
            "no_observed_change_since_navigation"
        } else {
            "navigation_untracked"
        };
        result["page_freshness"] = json!({
            "status": status, "tab_id": tab,
            "workspace_revision": self.revision,
            "navigation_revision": baseline.map(|p| p.revision),
            "changed_inputs": changed_inputs,
            "loaded_version_verified": false,
            "scope": if baseline.is_some_and(|p| !p.inputs.is_empty()) { "declared_navigation_inputs" } else { "observed_workspace_operations" },
            "guidance": "Source/operation chronology only, not loaded-build identity. configure does not reload. After relevant changes, explicitly navigate/reload or verify hot reload/the running build before judging the edit; do not replay inputs automatically. Untracked external writes, caches and server builds may differ."
        });
    }
}

pub fn needs_revalidation(value: &Value) -> bool {
    matches!(
        value["status"].as_str(),
        Some(
            "changed_during_observation"
                | "declared_inputs_changed_since_navigation"
                | "workspace_changed_since_navigation"
        )
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    fn result(hash: &str) -> Value {
        json!({"ok":true,"tab_id":"a","artifact_observation":{"before":{"source.js":{"sha256":hash}},"after":{"source.js":{"sha256":hash}}}})
    }
    #[test]
    fn resize_does_not_refresh_navigation_and_other_tabs_do_not_clear_it() {
        let mut t = Tracker::default();
        t.annotate(0, &json!({"action":"open"}), &mut result("v1"));
        t.changed();
        let mut resized = result("v2");
        t.annotate(1, &json!({"action":"configure","tab_id":"a"}), &mut resized);
        assert_eq!(
            resized["page_freshness"]["status"],
            "declared_inputs_changed_since_navigation"
        );
        t.annotate(
            1,
            &json!({"action":"new_tab"}),
            &mut json!({"ok":true,"tab_id":"b"}),
        );
        let mut observed = result("v2");
        t.annotate(1, &json!({"action":"observe","tab_id":"a"}), &mut observed);
        assert!(needs_revalidation(&observed["page_freshness"]));
        t.annotate(1, &json!({"action":"open","tab_id":"a"}), &mut observed);
        assert_eq!(
            observed["page_freshness"]["status"],
            "no_observed_change_since_navigation"
        );
        assert_eq!(observed["page_freshness"]["loaded_version_verified"], false);
    }
    #[test]
    fn external_changes_and_changes_during_navigation_are_not_fresh() {
        let mut t = Tracker::default();
        t.annotate(0, &json!({"action":"open"}), &mut result("v1"));
        assert_eq!(t.inputs("a"), vec!["source.js"]);
        let mut probe = result("v2");
        t.annotate(0, &json!({"action":"evaluate","tab_id":"a"}), &mut probe);
        assert!(needs_revalidation(&probe["page_freshness"]));
        probe["artifact_observation"]["before"]["source.js"]["sha256"] = "v1".into();
        t.annotate(0, &json!({"action":"open","tab_id":"a"}), &mut probe);
        assert_eq!(
            probe["page_freshness"]["status"],
            "changed_during_observation"
        );
        assert!(t.inputs("a").is_empty());
    }
    #[test]
    fn failed_navigation_and_restart_leave_unknown_identity() {
        let mut t = Tracker::default();
        t.annotate(0, &json!({"action":"open"}), &mut result("v1"));
        t.annotate(
            0,
            &json!({"action":"open","tab_id":"a"}),
            &mut json!({"ok":false}),
        );
        for mut tracker in [t, Tracker::default()] {
            let mut probe = result("v1");
            tracker.annotate(0, &json!({"action":"observe","tab_id":"a"}), &mut probe);
            assert_eq!(probe["page_freshness"]["status"], "navigation_untracked");
        }
    }

    #[test]
    fn declared_scope_preserves_unrelated_edits_but_unscoped_pages_need_revalidation() {
        let mut t = Tracker::default();
        t.annotate(0, &json!({"action":"open"}), &mut result("v1"));
        t.annotate(
            0,
            &json!({"action":"open"}),
            &mut json!({"ok":true,"tab_id":"b"}),
        );
        t.changed();
        let mut scoped = result("v1");
        t.annotate(1, &json!({"action":"observe","tab_id":"a"}), &mut scoped);
        assert!(!needs_revalidation(&scoped["page_freshness"]));
        let mut unscoped = json!({"ok":true,"tab_id":"b"});
        t.annotate(
            1,
            &json!({"action":"configure","tab_id":"b"}),
            &mut unscoped,
        );
        assert_eq!(
            unscoped["page_freshness"]["status"],
            "workspace_changed_since_navigation"
        );
        let mut loaded = result("v1");
        loaded["url"] = "http://localhost/first".into();
        t.annotate(1, &json!({"action":"open","tab_id":"a"}), &mut loaded);
        loaded["url"] = "http://localhost/other".into();
        t.annotate(1, &json!({"action":"observe","tab_id":"a"}), &mut loaded);
        assert_eq!(loaded["page_freshness"]["status"], "navigation_untracked");
    }
}
