//! Account-scoped transactional journal. Hosts persist a prepared state before committing it.
use crate::{
    commands,
    operations::{Operation, Projection, checkpoint_basis, project},
};
use anyhow::{Result, ensure};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct State {
    pub version: u32,
    pub account: String,
    pub actor: String,
    pub revision: u64,
    pub operations: BTreeMap<String, Operation>,
    pub pending: BTreeSet<String>,
}

/// Immutable preparation is an exact candidate, not an independently writable replica.
#[derive(Clone, Debug, Serialize)]
pub struct Prepared {
    previous_revision: u64,
    state: State,
    #[serde(skip)]
    journal_id: u128,
}
impl Prepared {
    pub fn state(&self) -> &State {
        &self.state
    }
}

pub struct Journal {
    state: State,
    id: u128,
}
fn instance_id() -> u128 {
    use rand::Rng;
    rand::rng().random()
}
impl Journal {
    pub fn new(account: String, actor: String) -> Result<Self> {
        ensure!(
            !account.is_empty() && !actor.is_empty(),
            "missing account or actor"
        );
        Ok(Self {
            state: State {
                version: 1,
                account,
                actor,
                revision: 0,
                operations: BTreeMap::new(),
                pending: BTreeSet::new(),
            },
            id: instance_id(),
        })
    }
    pub fn restore(account: &str, state: State) -> Result<Self> {
        ensure!(
            state.version == 1 && state.account == account,
            "journal belongs to another account or version"
        );
        ensure!(
            !state.actor.is_empty()
                && state
                    .operations
                    .iter()
                    .all(|(id, op)| id == &op.id && op.valid()),
            "invalid journal"
        );
        ensure!(
            state
                .pending
                .iter()
                .all(|id| state.operations.contains_key(id)),
            "pending operation missing from journal"
        );
        Ok(Self {
            state,
            id: instance_id(),
        })
    }
    pub fn state(&self) -> &State {
        &self.state
    }
    pub fn projection(&self, aliases: &BTreeMap<String, String>) -> Projection {
        project(
            &self.state.operations.values().cloned().collect::<Vec<_>>(),
            aliases,
        )
    }
    fn prepared(&self, mut state: State) -> Result<Prepared> {
        if state != self.state {
            state.revision = self
                .state
                .revision
                .checked_add(1)
                .ok_or_else(|| anyhow::anyhow!("journal revision overflow"))?;
        }
        Ok(Prepared {
            previous_revision: self.state.revision,
            state,
            journal_id: self.id,
        })
    }
    pub fn prepare_merge(
        &self,
        incoming: Vec<Operation>,
        acknowledged: BTreeSet<String>,
    ) -> Result<Prepared> {
        let mut state = self.state.clone();
        for op in incoming {
            ensure!(op.valid(), "invalid operation");
            ensure!(
                state.operations.get(&op.id).is_none_or(|old| old == &op),
                "immutable operation ID content conflict"
            );
            state.operations.insert(op.id.clone(), op);
        }
        // Acknowledgements are explicit transport receipts, never inferred from download.
        for id in acknowledged {
            state.pending.remove(&id);
        }
        self.prepared(state)
    }
    pub fn prepare_command(
        &self,
        request: Value,
        owner: &str,
        aliases: &BTreeMap<String, String>,
    ) -> Result<Prepared> {
        let counter = self
            .state
            .operations
            .values()
            .map(|op| op.counter)
            .max()
            .unwrap_or(0)
            .checked_add(1)
            .filter(|n| *n < i64::MAX)
            .ok_or_else(|| anyhow::anyhow!("logical clock overflow"))?;
        let op = commands::build(
            request,
            self.projection(aliases).fields,
            &self.state.actor,
            counter,
            owner,
            aliases,
        )?;
        let mut state = self.state.clone();
        state.pending.insert(op.id.clone());
        state.operations.insert(op.id.clone(), op);
        self.prepared(state)
    }
    pub fn prepare_checkpoint(&self) -> Result<Prepared> {
        ensure!(
            self.state.pending.is_empty(),
            "unacknowledged operations cannot be compacted"
        );
        let basis = checkpoint_basis(&self.state.operations.values().cloned().collect::<Vec<_>>());
        let mut state = self.state.clone();
        state.operations.retain(|id, _| basis.contains(id));
        self.prepared(state)
    }
    /// Call only after the encrypted state/outbox durability barrier succeeds.
    pub fn commit(&mut self, prepared: Prepared) -> Result<()> {
        ensure!(
            prepared.previous_revision == self.state.revision,
            "stale prepared journal"
        );
        ensure!(
            prepared.journal_id == self.id,
            "prepared journal belongs to another host"
        );
        ensure!(
            prepared.state.account == self.state.account
                && prepared.state.actor == self.state.actor,
            "prepared journal identity changed"
        );
        self.state = prepared.state;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    fn journal() -> Journal {
        Journal::new("account-a".into(), "mac-a".into()).unwrap()
    }
    #[test]
    fn failed_persistence_never_commits_or_consumes_a_clock() {
        let mut journal = journal();
        let candidate = journal
            .prepare_command(
                json!({"op":"create_workspace","name":"demo"}),
                "machine",
                &BTreeMap::new(),
            )
            .unwrap();
        assert!(journal.state().operations.is_empty());
        let exact_bytes = serde_json::to_vec(&candidate.state).unwrap();
        // Host may retry these exact bytes after a failed write; do not regenerate the OP.
        assert_eq!(exact_bytes, serde_json::to_vec(&candidate.state).unwrap());
        journal.commit(candidate).unwrap();
        assert_eq!(journal.state().pending.len(), 1);
        assert_eq!(
            journal.state().operations.values().next().unwrap().counter,
            1
        );
    }
    #[test]
    fn incoming_cannot_clear_unsent_operations_and_id_conflicts_are_atomic() {
        let mut journal = journal();
        let candidate = journal
            .prepare_command(
                json!({"op":"create_workspace","name":"demo"}),
                "machine",
                &BTreeMap::new(),
            )
            .unwrap();
        journal.commit(candidate).unwrap();
        let original = journal.state().clone();
        let op = original.operations.values().next().unwrap().clone();
        let candidate = journal
            .prepare_merge(vec![op.clone()], BTreeSet::new())
            .unwrap();
        journal.commit(candidate).unwrap();
        assert_eq!(*journal.state(), original);
        let mut conflicting = op.clone();
        conflicting.actor = "other".into();
        assert!(
            journal
                .prepare_merge(vec![conflicting], BTreeSet::from([op.id.clone()]))
                .is_err()
        );
        assert_eq!(*journal.state(), original);
        assert!(journal.prepare_checkpoint().is_err());
        let candidate = journal
            .prepare_merge(vec![], BTreeSet::from([op.id]))
            .unwrap();
        journal.commit(candidate).unwrap();
        assert!(journal.state().pending.is_empty());
    }
    #[test]
    fn stale_candidates_and_cross_account_recovery_are_rejected() {
        let mut journal = journal();
        let a = journal
            .prepare_command(
                json!({"op":"create_workspace","name":"demo"}),
                "machine",
                &BTreeMap::new(),
            )
            .unwrap();
        let b = journal
            .prepare_command(
                json!({"op":"create_workspace","name":"proton"}),
                "machine",
                &BTreeMap::new(),
            )
            .unwrap();
        journal.commit(a).unwrap();
        assert!(journal.commit(b).is_err());
        assert!(Journal::restore("account-b", journal.state().clone()).is_err());
        let restored = Journal::restore("account-a", journal.state().clone()).unwrap();
        assert_eq!(restored.state(), journal.state());
    }
}
