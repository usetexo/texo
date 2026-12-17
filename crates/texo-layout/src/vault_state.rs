//! Resident incremental operation state for native encrypted vaults.
//! Eliminates O(N) full-journal FFI serialization and O(N) CRDT replay on every
//! local edit, archive, lifecycle poll, and read snapshot publication.
use crate::{
    file_store, host,
    operations::{self, BasisTracker, Fields, LegacyField, Operation, ProjectionState},
    replica::{self, Index},
};
use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::Path,
};

#[derive(Clone)]
struct StoredOp {
    op: Operation,
    valid: bool,
}

#[derive(Default)]
pub struct VaultState {
    ops: BTreeMap<String, StoredOp>,
    index_cache: Option<Index>,
    basis_cache: Option<BasisTracker>,
    projection_cache: Option<ProjectionState>,
    explicit_placement_cache: Option<BTreeSet<String>>,
}

impl VaultState {
    pub fn new() -> Self {
        Self::default()
    }

    fn invalidate_caches(&mut self) {
        self.index_cache = None;
        self.basis_cache = None;
        self.projection_cache = None;
        self.explicit_placement_cache = None;
    }

    fn record_explicit_placement(set: &mut BTreeSet<String>, op: &Operation) {
        if matches!(op.intent.as_str(), "edit" | "lifecycle") {
            for c in &op.changes {
                if c.path.len() == 3 && c.path[0] == "session" && c.path[2] == "workspace" {
                    set.insert(c.path[1].clone());
                }
            }
        }
    }

    pub fn upsert(&mut self, operations: Vec<Operation>) {
        for op in operations {
            if let Some(existing) = self.ops.get(&op.id) {
                if existing.op == op {
                    continue;
                }
                let valid = op.valid();
                self.ops.insert(op.id.clone(), StoredOp { op, valid });
                self.invalidate_caches();
            } else {
                let valid = op.valid();
                if let Some(index) = &mut self.index_cache {
                    index.insert(&op);
                }
                if let Some(basis) = &mut self.basis_cache {
                    basis.insert(&op, valid);
                }
                if let Some(proj) = &mut self.projection_cache {
                    proj.insert(&op, valid);
                }
                if let Some(explicit) = &mut self.explicit_placement_cache {
                    Self::record_explicit_placement(explicit, &op);
                }
                self.ops.insert(op.id.clone(), StoredOp { op, valid });
            }
        }
    }

    pub fn remove(&mut self, ids: &[String]) {
        let mut removed = false;
        for id in ids {
            if self.ops.remove(id).is_some() {
                removed = true;
            }
        }
        if removed {
            self.invalidate_caches();
        }
    }

    pub fn clear(&mut self) {
        self.ops.clear();
        self.invalidate_caches();
    }

    fn ensure_index(&mut self) -> &Index {
        if self.index_cache.is_none() {
            let mut idx = Index::default();
            for entry in self.ops.values() {
                idx.insert(&entry.op);
            }
            self.index_cache = Some(idx);
        }
        self.index_cache.as_ref().unwrap()
    }

    fn ensure_basis(&mut self) -> &BasisTracker {
        if self.basis_cache.is_none() {
            let mut tracker = BasisTracker::default();
            for entry in self.ops.values() {
                tracker.insert(&entry.op, entry.valid);
            }
            self.basis_cache = Some(tracker);
        }
        self.basis_cache.as_ref().unwrap()
    }

    fn ensure_projection(&mut self, aliases: &BTreeMap<String, String>) -> &ProjectionState {
        let needs_rebuild = match &self.projection_cache {
            Some(proj) => &proj.aliases != aliases,
            None => true,
        };
        if needs_rebuild {
            let mut proj = ProjectionState::new(aliases.clone());
            for entry in self.ops.values() {
                proj.insert(&entry.op, entry.valid);
            }
            self.projection_cache = Some(proj);
        }
        self.projection_cache.as_ref().unwrap()
    }

    fn ensure_explicit_placements(&mut self) -> &BTreeSet<String> {
        if self.explicit_placement_cache.is_none() {
            let mut set = BTreeSet::new();
            for entry in self.ops.values() {
                Self::record_explicit_placement(&mut set, &entry.op);
            }
            self.explicit_placement_cache = Some(set);
        }
        self.explicit_placement_cache.as_ref().unwrap()
    }

    fn has_unseeded_domain(known_domains: &BTreeSet<Vec<String>>, local: &Fields) -> Result<bool> {
        for k in local.keys() {
            let path: Vec<String> = serde_json::from_str(k)?;
            if !known_domains.contains(&operations::domain(&path)) {
                return Ok(true);
            }
        }
        Ok(false)
    }

    pub fn projection_fields(&mut self, aliases: &BTreeMap<String, String>) -> Fields {
        self.ensure_projection(aliases).fields.clone()
    }

    pub fn snapshot(&mut self, aliases: &BTreeMap<String, String>) -> SnapshotResponse {
        let owned = replica::owned_sessions(self.ensure_index(), aliases);
        let proj = self.ensure_projection(aliases);
        SnapshotResponse {
            fields: proj.fields.clone(),
            owned,
            inactive: proj.inactive.clone(),
        }
    }

    pub fn inactive(&mut self, aliases: &BTreeMap<String, String>) -> BTreeSet<String> {
        self.ensure_projection(aliases).inactive.clone()
    }

    pub fn is_session_inactive(
        &mut self,
        identity: &str,
        aliases: &BTreeMap<String, String>,
    ) -> bool {
        let mut canonical = identity.to_string();
        if let Some((host, raw)) = identity.split_once('/') {
            if let Some(resolved) = host.strip_prefix("remote:").and_then(|h| aliases.get(h)) {
                canonical = format!("{resolved}/{raw}");
            }
        }
        self.ensure_projection(aliases)
            .inactive
            .contains(&canonical)
    }

    pub fn has_session_ownership(
        &mut self,
        identity: &str,
        aliases: &BTreeMap<String, String>,
    ) -> bool {
        replica::has_session_ownership(self.ensure_index(), identity, aliases)
    }

    pub fn has_explicit_placement(&mut self, identity: &str) -> bool {
        self.ensure_explicit_placements().contains(identity)
    }

    pub fn checkpoint_basis(
        &mut self,
        extra: &[Operation],
        extra_inactive: &BTreeSet<String>,
    ) -> BTreeSet<String> {
        let mut all: Vec<Operation> = self.ops.values().map(|e| e.op.clone()).collect();
        for op in extra {
            if !self.ops.contains_key(&op.id) {
                all.push(op.clone());
            }
        }
        operations::checkpoint_basis_excluding(&all, extra_inactive)
    }

    pub fn redundant_observations(&self) -> BTreeMap<String, String> {
        let mut groups: BTreeMap<String, Vec<&str>> = BTreeMap::new();
        for entry in self.ops.values() {
            if !entry.valid || entry.op.intent != "observe" {
                continue;
            }
            let content = serde_json::to_string(&json!({
                "actor": entry.op.actor,
                "counter": entry.op.counter,
                "changes": entry.op.changes,
            }))
            .unwrap();
            groups.entry(content).or_default().push(&entry.op.id);
        }
        let mut result = BTreeMap::new();
        for ids in groups.values() {
            if let Some(keep) = ids.iter().max() {
                for id in ids.iter().filter(|id| *id != keep) {
                    result.insert((*id).to_string(), (*keep).to_string());
                }
            }
        }
        result
    }

    pub fn prepare_archive(
        &mut self,
        session: &str,
        archived: bool,
        writer: &str,
    ) -> Result<Vec<Operation>> {
        let max_counter = self.ensure_index().counter;
        let proj = self.ensure_projection(&BTreeMap::new());
        replica::archive_from_registers(&proj.registers, max_counter, session, archived, writer)
    }

    pub fn seed(
        &mut self,
        legacy: BTreeMap<String, LegacyField>,
        local: Fields,
    ) -> Result<Option<Operation>> {
        if legacy.is_empty() && !Self::has_unseeded_domain(&self.ensure_index().domains, &local)? {
            return Ok(None);
        }
        let domains = self.ensure_index().domains.clone();
        operations::seed(legacy, local, domains)
    }

    pub fn collect(&mut self, req: CollectRequest) -> Result<Vec<Operation>> {
        let mut added = Vec::new();
        let needs_seed = !req.legacy.is_empty()
            || Self::has_unseeded_domain(&self.ensure_index().domains, &req.local)?;
        let seed = if needs_seed {
            let domains = self.ensure_index().domains.clone();
            operations::seed(req.legacy, req.local, domains)?
        } else {
            None
        };

        let changes = if let Some(seed_op) = &seed {
            added.push(seed_op.clone());
            let mut effective_index = self.ensure_index().clone();
            effective_index.insert(seed_op);
            let mut effective_proj = self.ensure_projection(&BTreeMap::new()).clone();
            effective_proj.insert(seed_op, seed_op.valid());
            let changes = replica::collect_changes(
                &effective_index,
                &effective_proj.fields,
                &req.writer,
                req.source.as_ref(),
                &req.archived,
                &req.removing,
            );
            let max_counter = effective_index.counter;
            if !changes.is_empty() {
                let op = Operation {
                    kind: "workspace-operation-v1".into(),
                    id: crate::commands::random_id(),
                    actor: req.writer,
                    counter: replica::next_counter(max_counter)?,
                    intent: "lifecycle".into(),
                    changes,
                };
                ensure!(op.valid(), "invalid lifecycle operation");
                added.push(op);
            }
            return Ok(added);
        } else {
            // Ensure both caches are warm before borrowing them.
            let _ = self.ensure_index();
            let _ = self.ensure_projection(&BTreeMap::new());
            let idx = self.index_cache.as_ref().unwrap();
            let proj = self.projection_cache.as_ref().unwrap();
            replica::collect_changes(
                idx,
                &proj.fields,
                &req.writer,
                req.source.as_ref(),
                &req.archived,
                &req.removing,
            )
        };

        if !changes.is_empty() {
            let max_counter = self.ensure_index().counter;
            let op = Operation {
                kind: "workspace-operation-v1".into(),
                id: crate::commands::random_id(),
                actor: req.writer,
                counter: replica::next_counter(max_counter)?,
                intent: "lifecycle".into(),
                changes,
            };
            ensure!(op.valid(), "invalid lifecycle operation");
            added.push(op);
        }
        Ok(added)
    }

    pub fn prepare_edit(&mut self, req: PrepareEditRequest) -> Result<PreparedEditResponse> {
        let cached_core = match &req.core_root {
            Some(root) => {
                let root_path = Path::new(root);
                Some(file_store::operation_context_cached(
                    &host::host_dir(root_path),
                    &host::account_fingerprint(root_path),
                )?)
            }
            None => None,
        };
        let extra_core_ids: BTreeSet<String>;
        let (core_slice, core_ids): (&[Operation], &BTreeSet<String>) = match &cached_core {
            Some(store) => (&store.basis, &store.basis_ids),
            None => {
                extra_core_ids = req.extra_context.iter().map(|o| o.id.clone()).collect();
                (&req.extra_context, &extra_core_ids)
            }
        };

        let core_only: Vec<&Operation> = core_slice
            .iter()
            .filter(|op| !self.ops.contains_key(&op.id))
            .collect();

        let needs_basis = req.forwarding_to_core
            && (req.old != req.new || !req.placing.is_empty() || !req.moving.is_empty());

        let mut added = Vec::new();
        let intent = if req.automatic { "observe" } else { "edit" }.to_string();

        if core_only.is_empty() {
            let needs_seed = !req.legacy.is_empty()
                || Self::has_unseeded_domain(&self.ensure_index().domains, &req.old)?;
            let seed = if needs_seed {
                let domains = self.ensure_index().domains.clone();
                operations::seed(req.legacy, req.old.clone(), domains)?
            } else {
                None
            };

            if let Some(seed_op) = seed {
                added.push(seed_op.clone());
                let mut effective_index = self.ensure_index().clone();
                effective_index.insert(&seed_op);
                let mut effective_proj = self.ensure_projection(&req.aliases).clone();
                effective_proj.insert(&seed_op, seed_op.valid());
                let n = replica::next_counter(effective_index.counter)?;
                if let Some(mut op) = operations::edit_with_current(
                    req.old,
                    req.new,
                    &effective_proj.fields,
                    req.writer,
                    n,
                    intent,
                    req.placing,
                    BTreeSet::new(),
                    req.moving,
                )? {
                    if req.automatic {
                        replica::filter_automatic_changes(&mut op, &effective_index, &req.aliases);
                    }
                    if !op.changes.is_empty() {
                        added.push(op);
                    }
                }
            } else {
                let _ = self.ensure_index();
                let _ = self.ensure_projection(&req.aliases);
                let idx = self.index_cache.as_ref().unwrap();
                let proj = self.projection_cache.as_ref().unwrap();
                let n = replica::next_counter(idx.counter)?;
                if let Some(mut op) = operations::edit_with_current(
                    req.old,
                    req.new,
                    &proj.fields,
                    req.writer,
                    n,
                    intent,
                    req.placing,
                    BTreeSet::new(),
                    req.moving,
                )? {
                    if req.automatic {
                        replica::filter_automatic_changes(&mut op, idx, &req.aliases);
                    }
                    if !op.changes.is_empty() {
                        added.push(op);
                    }
                }
            }
        } else {
            let mut effective_index = self.ensure_index().clone();
            let mut effective_proj = self.ensure_projection(&req.aliases).clone();
            for &op in &core_only {
                effective_index.insert(op);
                effective_proj.insert(op, op.valid());
            }
            let needs_seed = !req.legacy.is_empty()
                || Self::has_unseeded_domain(&effective_index.domains, &req.old)?;
            if needs_seed {
                if let Some(seed_op) =
                    operations::seed(req.legacy, req.old.clone(), effective_index.domains.clone())?
                {
                    effective_index.insert(&seed_op);
                    effective_proj.insert(&seed_op, seed_op.valid());
                    added.push(seed_op);
                }
            }
            let n = replica::next_counter(effective_index.counter)?;
            if let Some(mut op) = operations::edit_with_current(
                req.old,
                req.new,
                &effective_proj.fields,
                req.writer,
                n,
                intent,
                req.placing,
                BTreeSet::new(),
                req.moving,
            )? {
                if req.automatic {
                    replica::filter_automatic_changes(&mut op, &effective_index, &req.aliases);
                }
                if !op.changes.is_empty() {
                    added.push(op);
                }
            }
        }

        let mut forwarded_ids: Vec<String> = Vec::new();
        let added_ids: BTreeSet<&str> = added.iter().map(|op| op.id.as_str()).collect();
        forwarded_ids.extend(added.iter().map(|op| op.id.clone()));

        if needs_basis {
            let mut extra: Vec<(&Operation, bool)> =
                Vec::with_capacity(core_only.len() + added.len());
            for &op in &core_only {
                extra.push((op, op.valid()));
            }
            for op in &added {
                extra.push((op, true));
            }
            let basis = self.ensure_basis();
            if extra.is_empty() {
                for id in basis.refcounts().keys() {
                    if !added_ids.contains(id.as_str()) && !core_ids.contains(id) {
                        forwarded_ids.push(id.clone());
                    }
                }
            } else {
                let delta = basis.delta_refcounts(&extra);
                for (id, &count) in basis.refcounts() {
                    if added_ids.contains(id.as_str()) || core_ids.contains(id) {
                        continue;
                    }
                    let adj = delta.get(id).copied().unwrap_or(0);
                    if (count as isize) + adj > 0 {
                        forwarded_ids.push(id.clone());
                    }
                }
            }
        }
        forwarded_ids.sort();
        forwarded_ids.dedup();
        Ok(PreparedEditResponse {
            added,
            forwarded_ids,
        })
    }
}

#[derive(Serialize)]
pub struct ProjectionFieldsResponse {
    pub fields: Fields,
}

#[derive(Serialize)]
pub struct SnapshotResponse {
    pub fields: Fields,
    pub owned: BTreeSet<String>,
    pub inactive: BTreeSet<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PrepareEditRequest {
    pub old: Fields,
    pub new: Fields,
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
    #[serde(default)]
    pub forwarding_to_core: bool,
    #[serde(default)]
    pub core_root: Option<String>,
    #[serde(default)]
    pub extra_context: Vec<Operation>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PreparedEditResponse {
    pub added: Vec<Operation>,
    pub forwarded_ids: Vec<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CollectRequest {
    #[serde(default)]
    pub legacy: BTreeMap<String, LegacyField>,
    pub local: Fields,
    pub writer: String,
    #[serde(default)]
    pub source: Option<BTreeSet<String>>,
    #[serde(default)]
    pub archived: BTreeSet<String>,
    #[serde(default)]
    pub removing: BTreeSet<String>,
}

#[derive(Deserialize)]
#[serde(tag = "method", rename_all = "snake_case")]
enum VaultRequest {
    Upsert {
        operations: Vec<Operation>,
    },
    Remove {
        ids: Vec<String>,
    },
    Clear {},
    Projection {
        #[serde(default)]
        aliases: BTreeMap<String, String>,
    },
    Snapshot {
        #[serde(default)]
        aliases: BTreeMap<String, String>,
    },
    Inactive {
        #[serde(default)]
        aliases: BTreeMap<String, String>,
    },
    IsSessionInactive {
        identity: String,
        #[serde(default)]
        aliases: BTreeMap<String, String>,
    },
    HasSessionOwnership {
        identity: String,
        #[serde(default)]
        aliases: BTreeMap<String, String>,
    },
    HasExplicitPlacement {
        identity: String,
    },
    CheckpointBasis {
        #[serde(default)]
        extra: Vec<Operation>,
        #[serde(default, rename = "inactiveSessions")]
        inactive_sessions: BTreeSet<String>,
    },
    RedundantObservations {},
    PrepareEdit(PrepareEditRequest),
    PrepareArchive {
        session: String,
        archived: bool,
        writer: String,
    },
    Collect(CollectRequest),
    Seed {
        #[serde(default)]
        legacy: BTreeMap<String, LegacyField>,
        #[serde(default)]
        local: Fields,
    },
}

#[derive(Deserialize)]
struct VaultEnvelope {
    version: u64,
    #[serde(flatten)]
    request: VaultRequest,
}

pub fn dispatch_bytes(state: &mut VaultState, bytes: &[u8]) -> Result<Value> {
    let envelope: VaultEnvelope = serde_json::from_slice(bytes)?;
    ensure!(envelope.version == 1, "unsupported domain ABI version");
    match envelope.request {
        VaultRequest::Upsert { operations } => {
            state.upsert(operations);
            Ok(Value::Bool(true))
        }
        VaultRequest::Remove { ids } => {
            state.remove(&ids);
            Ok(Value::Bool(true))
        }
        VaultRequest::Clear {} => {
            state.clear();
            Ok(Value::Bool(true))
        }
        VaultRequest::Projection { aliases } => Ok(serde_json::to_value(
            ProjectionFieldsResponse {
                fields: state.projection_fields(&aliases),
            },
        )?),
        VaultRequest::Snapshot { aliases } => Ok(serde_json::to_value(state.snapshot(&aliases))?),
        VaultRequest::Inactive { aliases } => Ok(serde_json::to_value(state.inactive(&aliases))?),
        VaultRequest::IsSessionInactive { identity, aliases } => Ok(Value::Bool(
            state.is_session_inactive(&identity, &aliases),
        )),
        VaultRequest::HasSessionOwnership { identity, aliases } => Ok(Value::Bool(
            state.has_session_ownership(&identity, &aliases),
        )),
        VaultRequest::HasExplicitPlacement { identity } => {
            Ok(Value::Bool(state.has_explicit_placement(&identity)))
        }
        VaultRequest::CheckpointBasis {
            extra,
            inactive_sessions,
        } => Ok(serde_json::to_value(
            state.checkpoint_basis(&extra, &inactive_sessions),
        )?),
        VaultRequest::RedundantObservations {} => {
            Ok(serde_json::to_value(state.redundant_observations())?)
        }
        VaultRequest::PrepareEdit(req) => Ok(serde_json::to_value(state.prepare_edit(req)?)?),
        VaultRequest::PrepareArchive {
            session,
            archived,
            writer,
        } => Ok(serde_json::to_value(
            state.prepare_archive(&session, archived, &writer)?,
        )?),
        VaultRequest::Collect(req) => Ok(serde_json::to_value(state.collect(req)?)?),
        VaultRequest::Seed { legacy, local } => {
            Ok(json!({ "operation": state.seed(legacy, local)? }))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::operations::Change;

    fn make_op(
        id: &str,
        actor: &str,
        counter: i64,
        intent: &str,
        changes: Vec<Change>,
    ) -> Operation {
        Operation {
            kind: "workspace-operation-v1".into(),
            id: id.into(),
            actor: actor.into(),
            counter,
            intent: intent.into(),
            changes,
        }
    }

    #[test]
    fn incremental_vault_state_matches_full_replay_across_lifecycle_aliases_and_removals() {
        let mut vault = VaultState::new();
        let mut all: BTreeMap<String, Operation> = BTreeMap::new();
        let alias_sets = [
            BTreeMap::new(),
            BTreeMap::from([("core".into(), "stable".into())]),
            BTreeMap::from([
                ("core".into(), "stable".into()),
                ("alt".into(), "stable".into()),
            ]),
        ];

        for i in 0..160 {
            let identity = match i % 3 {
                0 => format!("remote:core/s{}", i % 11),
                1 => format!("stable/s{}", i % 11),
                _ => format!("remote:alt/s{}", i % 11),
            };
            let intent = match i % 5 {
                0 => "seed",
                1 => "observe",
                2 => "lifecycle",
                _ => "edit",
            };
            let changes = match i % 6 {
                0 => vec![
                    Change {
                        path: vec!["session".into(), identity.clone(), "workspace".into()],
                        value: Some(operations::value(&json!(format!("w{}", i % 2)))),
                        legacy_time: if intent == "seed" {
                            Some(i as f64)
                        } else {
                            None
                        },
                        legacy_writer: if intent == "seed" {
                            Some(format!("legacy-{}", i % 3))
                        } else {
                            None
                        },
                    },
                    Change {
                        path: vec!["session".into(), identity.clone(), "order".into()],
                        value: Some(operations::value(&json!(i))),
                        legacy_time: if intent == "seed" {
                            Some(i as f64)
                        } else {
                            None
                        },
                        legacy_writer: None,
                    },
                ],
                1 => vec![Change {
                    path: vec!["session".into(), identity.clone(), "archived".into()],
                    value: Some(operations::value(&json!(i % 4 != 0))),
                    legacy_time: None,
                    legacy_writer: None,
                }],
                2 => vec![Change {
                    path: vec!["session".into(), identity.clone(), "deleted".into()],
                    value: Some(operations::value(&json!(i % 12 == 2))),
                    legacy_time: None,
                    legacy_writer: None,
                }],
                3 => vec![Change {
                    path: vec!["session".into(), identity.clone(), "note".into()],
                    value: Some(operations::value(&json!(format!("n{i}")))),
                    legacy_time: None,
                    legacy_writer: None,
                }],
                4 => vec![Change {
                    path: vec![
                        "workspace".into(),
                        format!("w{}", i % 2),
                        "cwd".into(),
                        "@remote:core".into(),
                    ],
                    value: Some(operations::value(&json!(format!("/tmp/{i}")))),
                    legacy_time: None,
                    legacy_writer: None,
                }],
                _ => vec![Change {
                    path: vec!["workspace".into(), format!("w{}", i % 3), "name".into()],
                    value: Some(operations::value(&json!(format!("WS-{i}")))),
                    legacy_time: None,
                    legacy_writer: None,
                }],
            };
            let op = make_op(
                &format!("op-{i:04}"),
                &format!("actor-{}", i % 4),
                if intent == "observe" { 0 } else { (i / 2) as i64 },
                intent,
                changes,
            );
            all.insert(op.id.clone(), op.clone());
            vault.upsert(vec![op]);

            // Exercise removal and replacement paths too.
            if i > 20 && i % 25 == 0 {
                let drop_id = format!("op-{:04}", i - 15);
                all.remove(&drop_id);
                vault.remove(&[drop_id]);
            }

            if i % 10 == 0 || i == 159 {
                let slice: Vec<Operation> = all.values().cloned().collect();
                assert_eq!(
                    vault.checkpoint_basis(&[], &BTreeSet::new()),
                    operations::checkpoint_basis(&slice)
                );
                assert_eq!(
                    vault.redundant_observations(),
                    operations::redundant_observations(&slice)
                );
                let expected_idx = replica::index(&slice);
                for aliases in &alias_sets {
                    let expected_proj = operations::project(&slice, aliases);
                    let expected_inactive = operations::inactive(&slice, aliases);
                    let snap = vault.snapshot(aliases);
                    assert_eq!(snap.fields, expected_proj.fields, "fields mismatch at step {i}");
                    assert_eq!(
                        snap.inactive, expected_inactive,
                        "inactive mismatch at step {i}"
                    );
                    assert_eq!(
                        snap.owned,
                        replica::owned_sessions(&expected_idx, aliases),
                        "owned mismatch at step {i}"
                    );
                    for s in 0..11 {
                        let sid = format!("remote:core/s{s}");
                        assert_eq!(
                            vault.has_session_ownership(&sid, aliases),
                            replica::has_session_ownership(&expected_idx, &sid, aliases)
                        );
                        let canonical = if let Some(host) = aliases.get("core") {
                            format!("{host}/s{s}")
                        } else {
                            sid.clone()
                        };
                        assert_eq!(
                            vault.is_session_inactive(&sid, aliases),
                            expected_inactive.contains(&canonical)
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn prepare_edit_with_core_root_matches_legacy_prepare_edit_with_basis() {
        let root = std::env::temp_dir().join(format!("texo-vault-core-{}", rand::random::<u128>()));
        std::fs::create_dir_all(&root).unwrap();
        let ws_op = make_op(
            "op-ws",
            "mac",
            1,
            "edit",
            vec![
                Change {
                    path: vec!["workspace".into(), "w1".into(), "name".into()],
                    value: Some(operations::value(&json!("Work"))),
                    legacy_time: None,
                    legacy_writer: None,
                },
                Change {
                    path: vec!["session".into(), "mac/s1".into(), "workspace".into()],
                    value: Some(operations::value(&json!("w1"))),
                    legacy_time: None,
                    legacy_writer: None,
                },
                Change {
                    path: vec!["session".into(), "mac/s1".into(), "tags".into()],
                    value: Some(operations::value(&json!(["old"]))),
                    legacy_time: None,
                    legacy_writer: None,
                },
            ],
        );
        // Vault has ws_op + extra_only_in_vault; Core has ws_op + core_ahead_op.
        let extra_vault = make_op(
            "op-vault-only",
            "mac",
            2,
            "edit",
            vec![Change {
                path: vec!["session".into(), "mac/s2".into(), "workspace".into()],
                value: Some(operations::value(&json!("w1"))),
                legacy_time: None,
                legacy_writer: None,
            }],
        );
        let core_ahead = make_op(
            "op-core-ahead",
            "core",
            10,
            "edit",
            vec![Change {
                path: vec!["session".into(), "mac/s1".into(), "note".into()],
                value: Some(operations::value(&json!("from-core"))),
                legacy_time: None,
                legacy_writer: None,
            }],
        );
        host::merge_operations(
            &root,
            &[
                serde_json::to_value(&ws_op).unwrap(),
                serde_json::to_value(&core_ahead).unwrap(),
            ],
        )
        .unwrap();

        let mut vault = VaultState::new();
        vault.upsert(vec![ws_op.clone(), extra_vault.clone()]);

        let mut old = BTreeMap::new();
        old.insert(
            operations::key(&["workspace".into(), "w1".into(), "name".into()]),
            operations::value(&json!("Work")),
        );
        old.insert(
            operations::key(&["session".into(), "mac/s1".into(), "workspace".into()]),
            operations::value(&json!("w1")),
        );
        old.insert(
            operations::key(&["session".into(), "mac/s1".into(), "tags".into()]),
            operations::value(&json!(["old"])),
        );
        let mut new = old.clone();
        new.insert(
            operations::key(&["session".into(), "mac/s1".into(), "tags".into()]),
            operations::value(&json!(["fresh"])),
        );

        let prepared = vault
            .prepare_edit(PrepareEditRequest {
                old: old.clone(),
                new: new.clone(),
                legacy: BTreeMap::new(),
                writer: "mac".into(),
                automatic: false,
                placing: BTreeSet::new(),
                moving: BTreeSet::new(),
                aliases: BTreeMap::new(),
                forwarding_to_core: true,
                core_root: Some(root.to_string_lossy().into_owned()),
                extra_context: vec![],
            })
            .unwrap();

        assert_eq!(prepared.added.len(), 1);
        assert_eq!(prepared.added[0].counter, 11); // respects core_ahead's clock!
        // Forwarded IDs must include the newly added op AND vault's missing basis dep `op-vault-only`,
        // but NOT `op-ws` (already in Core) and NOT `op-core-ahead` (Core-only).
        let forwarded: BTreeSet<String> = prepared.forwarded_ids.into_iter().collect();
        assert!(forwarded.contains(&prepared.added[0].id));
        assert!(forwarded.contains("op-vault-only"));
        assert!(!forwarded.contains("op-ws"));
        assert!(!forwarded.contains("op-core-ahead"));

        std::fs::remove_dir_all(root).unwrap();
    }
}
