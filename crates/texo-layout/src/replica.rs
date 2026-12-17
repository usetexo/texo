//! Journal policy, shared by encrypted native adapters and the mobile file host.
use crate::operations::{self, Change, Fields, LegacyField, Operation};
use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
#[derive(Clone, Default, Serialize)]
pub struct Index {
    pub(crate) domains: BTreeSet<Vec<String>>,
    pub(crate) sessions: BTreeSet<String>,
    pub(crate) deleted: BTreeSet<String>,
    #[serde(rename = "deletedSessions")]
    pub(crate) deleted_sessions: BTreeSet<String>,
    pub(crate) archives: BTreeMap<String, Archive>,
    pub(crate) counter: i64,
}
#[derive(Clone, Serialize)]
pub(crate) struct Archive {
    pub(crate) counter: i64,
    pub(crate) actor: String,
    pub(crate) id: String,
    pub(crate) value: Option<String>,
}
impl Index {
    pub(crate) fn insert(&mut self, op: &Operation) {
        self.counter = self.counter.max(op.counter);
        for c in &op.changes {
            self.domains.insert(operations::domain(&c.path));
            let id = c.path[1].clone();
            if c.path[0] == "session" {
                self.sessions.insert(id.clone());
            }
            if c.path.last().is_some_and(|s| s == "deleted")
                && c.value.as_deref() == Some("dHJ1ZQ==")
            {
                self.deleted.insert(id.clone());
                if c.path[0] == "session" {
                    self.deleted_sessions.insert(id.clone());
                }
            }
            if c.path[0] == "session" && c.path.len() == 3 && c.path[2] == "archived" {
                if self.archives.get(&id).is_none_or(|old| {
                    (old.counter, &old.actor, &old.id) < (op.counter, &op.actor, &op.id)
                }) {
                    self.archives.insert(
                        id,
                        Archive {
                            counter: op.counter,
                            actor: op.actor.clone(),
                            id: op.id.clone(),
                            value: c.value.clone(),
                        },
                    );
                }
            }
        }
    }
}
pub fn index(ops: &[Operation]) -> Index {
    let mut result = Index::default();
    for op in ops {
        result.insert(op);
    }
    result
}

pub(crate) fn has_session_ownership(
    index: &Index,
    identity: &str,
    aliases: &BTreeMap<String, String>,
) -> bool {
    let Some((host, raw)) = identity.split_once('/') else {
        return false;
    };
    let canonical_host = host
        .strip_prefix("remote:")
        .and_then(|h| aliases.get(h).map(String::as_str))
        .unwrap_or(host);
    let mut candidates = BTreeSet::new();
    candidates.insert(identity.to_string());
    candidates.insert(format!("{canonical_host}/{raw}"));
    for (name, target) in aliases {
        if target == canonical_host {
            candidates.insert(format!("remote:{name}/{raw}"));
        }
    }
    if candidates.iter().any(|c| {
        index
            .domains
            .contains(&vec!["session".into(), c.clone(), "placement".into()])
            || index.deleted_sessions.contains(c)
    }) {
        return true;
    }
    let best = candidates
        .iter()
        .filter_map(|c| index.archives.get(c))
        .max_by(|a, b| {
            (a.counter, a.actor.as_str(), a.id.as_str())
                .cmp(&(b.counter, b.actor.as_str(), b.id.as_str()))
        });
    best.is_some_and(|a| a.value.as_deref() == Some("dHJ1ZQ=="))
}

pub(crate) fn owned_sessions(
    index: &Index,
    aliases: &BTreeMap<String, String>,
) -> BTreeSet<String> {
    let mut owned = index.deleted_sessions.clone();
    for key in &index.domains {
        if key.len() >= 2 && key[0] == "session" {
            if has_session_ownership(index, &key[1], aliases) {
                owned.insert(key[1].clone());
            }
        }
    }
    for (identity, archive) in &index.archives {
        if archive.value.as_deref() == Some("dHJ1ZQ==") {
            owned.insert(identity.clone());
        }
    }
    owned
}

pub(crate) fn filter_automatic_changes(
    op: &mut Operation,
    known: &Index,
    aliases: &BTreeMap<String, String>,
) {
    let canonical = |id: &str| {
        if let Some((alias, raw)) = id.strip_prefix("remote:").and_then(|s| s.split_once('/')) {
            if let Some(host) = aliases.get(alias) {
                return format!("{host}/{raw}");
            }
        }
        id.to_string()
    };
    let owned: BTreeSet<String> = known
        .domains
        .iter()
        .filter(|p| p.len() == 3 && p[0] == "session" && p[2] == "placement")
        .map(|p| canonical(&p[1]))
        .chain(known.deleted_sessions.iter().map(|id| canonical(id)))
        .chain(
            known
                .archives
                .iter()
                .filter(|(_, a)| a.value.as_deref() == Some("dHJ1ZQ=="))
                .map(|(id, _)| canonical(id)),
        )
        .collect();
    op.changes
        .retain(|c| c.path[0] == "session" && !owned.contains(&canonical(&c.path[1])));
}

pub(crate) fn next_counter(max_counter: i64) -> Result<i64> {
    max_counter
        .checked_add(1)
        .filter(|n| *n < i64::MAX)
        .ok_or_else(|| anyhow::anyhow!("logical clock overflow"))
}

fn counter(ops: &[Operation]) -> Result<i64> {
    next_counter(ops.iter().map(|op| op.counter).max().unwrap_or(0))
}
#[derive(Deserialize)]
pub struct Edit {
    pub old: Fields,
    pub new: Fields,
    pub operations: Vec<Operation>,
    #[serde(default)]
    pub legacy: BTreeMap<String, LegacyField>,
    pub writer: String,
    #[serde(default)]
    pub automatic: bool,
    #[serde(default)]
    pub placing: BTreeSet<String>,
    #[serde(default)]
    pub moving: BTreeSet<Vec<String>>,
    #[serde(default)]
    pub aliases: BTreeMap<String, String>,
}
pub fn prepare_edit(mut input: Edit) -> Result<Vec<Operation>> {
    let mut added = Vec::new();
    let known = index(&input.operations);
    if let Some(seed) = operations::seed(input.legacy, input.old.clone(), known.domains)? {
        input.operations.push(seed.clone());
        added.push(seed);
    }
    let current = operations::project(&input.operations, &input.aliases).fields;
    let n = counter(&input.operations)?;
    if let Some(mut op) = operations::edit(operations::Edit {
        old: input.old,
        new: input.new,
        current,
        actor: input.writer,
        counter: n,
        intent: if input.automatic { "observe" } else { "edit" }.into(),
        placing: input.placing,
        removing: BTreeSet::new(),
        moving: input.moving,
    })? {
        if input.automatic {
            let known = index(&input.operations);
            filter_automatic_changes(&mut op, &known, &input.aliases);
        }
        if !op.changes.is_empty() {
            added.push(op);
        }
    }
    Ok(added)
}
#[derive(Deserialize)]
pub struct Collection {
    pub operations: Vec<Operation>,
    #[serde(default)]
    pub legacy: BTreeMap<String, LegacyField>,
    pub local: Fields,
    pub writer: String,
    pub source: Option<BTreeSet<String>>,
    #[serde(default)]
    pub archived: BTreeSet<String>,
    #[serde(default)]
    pub removing: BTreeSet<String>,
}
pub(crate) fn collect_changes(
    _known: &Index,
    _current: &Fields,
    _writer: &str,
    _source: Option<&BTreeSet<String>>,
    _archived: &BTreeSet<String>,
    _removing: &BTreeSet<String>,
) -> Vec<Change> {
    // Archived and deleted sessions are host-local and are not synced to the account vault.
    Vec::new()
}

pub fn collect(mut input: Collection) -> Result<Vec<Operation>> {
    let mut added = Vec::new();
    let known = index(&input.operations);
    if let Some(seed) = operations::seed(input.legacy, input.local, known.domains)? {
        input.operations.push(seed.clone());
        added.push(seed);
    }
    let known = index(&input.operations);
    let current = operations::project(&input.operations, &BTreeMap::new()).fields;
    let changes = collect_changes(
        &known,
        &current,
        &input.writer,
        input.source.as_ref(),
        &input.archived,
        &input.removing,
    );
    if !changes.is_empty() {
        let op = Operation {
            kind: "workspace-operation-v1".into(),
            id: crate::commands::random_id(),
            actor: input.writer,
            counter: counter(&input.operations)?,
            intent: "lifecycle".into(),
            changes,
        };
        ensure!(op.valid(), "invalid lifecycle operation");
        added.push(op);
    }
    Ok(added)
}

pub(crate) fn archive_from_registers(
    _registers: &BTreeMap<String, operations::Register>,
    _max_counter: i64,
    _session: &str,
    _archived: bool,
    _writer: &str,
) -> Result<Vec<Operation>> {
    // Archived state stays on each session's host broker and is not synced.
    Ok(vec![])
}

pub fn archive(
    _operations: &[Operation],
    _session: &str,
    _archived: bool,
    _writer: &str,
) -> Result<Vec<Operation>> {
    Ok(vec![])
}

#[cfg(test)]
mod lifecycle_tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn archive_and_collect_do_not_emit_synced_lifecycle_ops_while_historical_archive_still_projects() {
        let change = |v: bool| Change {
            path: vec!["session".into(), "core/a".into(), "archived".into()],
            value: Some(operations::value(&json!(v))),
            legacy_time: None,
            legacy_writer: None,
        };
        let archived = Operation {
            kind: "workspace-operation-v1".into(),
            id: "archive".into(),
            actor: "core".into(),
            counter: 1,
            intent: "lifecycle".into(),
            changes: vec![change(true)],
        };
        let seed = Operation {
            kind: "workspace-operation-v1".into(),
            id: "seed".into(),
            actor: "old".into(),
            counter: 90,
            intent: "seed".into(),
            changes: vec![change(false)],
        };
        let ops = vec![archived, seed];
        assert!(operations::inactive(&ops, &BTreeMap::new()).contains("core/a"));
        assert!(archive(&ops, "core/a", true, "core").unwrap().is_empty());
        assert!(archive(&ops, "core/a", false, "core").unwrap().is_empty());
        let idx = index(&ops);
        assert!(collect_changes(
            &idx,
            &BTreeMap::new(),
            "core",
            Some(&BTreeSet::new()),
            &BTreeSet::from(["core/a".into()]),
            &BTreeSet::from(["core/a".into()]),
        )
        .is_empty());
    }
}
