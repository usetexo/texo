use anyhow::Result;
use base64::{Engine, engine::general_purpose::STANDARD};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};

pub type Fields = BTreeMap<String, String>;
pub fn key(path: &[String]) -> String {
    serde_json::to_string(path).unwrap()
}
pub fn value(v: &serde_json::Value) -> String {
    STANDARD.encode(serde_json::to_vec(v).unwrap())
}
pub fn decoded(fields: &Fields, path: &[String]) -> Option<serde_json::Value> {
    let data = STANDARD.decode(fields.get(&key(path))?).ok()?;
    serde_json::from_slice(&data).ok()
}
fn hash(v: &[u8]) -> String {
    Sha256::digest(v)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn id() -> String {
    use rand::Rng;
    let bytes: [u8; 16] = rand::rng().random();
    let h: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &h[..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..]
    )
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Change {
    pub path: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(
        default,
        rename = "legacyTime",
        skip_serializing_if = "Option::is_none"
    )]
    pub legacy_time: Option<f64>,
    #[serde(
        default,
        rename = "legacyWriter",
        skip_serializing_if = "Option::is_none"
    )]
    pub legacy_writer: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Operation {
    pub kind: String,
    pub id: String,
    pub actor: String,
    pub counter: i64,
    pub intent: String,
    pub changes: Vec<Change>,
}

impl Operation {
    pub fn valid(&self) -> bool {
        self.kind == "workspace-operation-v1"
            && !self.id.is_empty()
            && self.id.chars().count() <= 160
            && !self.actor.is_empty()
            && self.actor.chars().count() <= 160
            && (0..i64::MAX).contains(&self.counter)
            && ["seed", "observe", "edit", "lifecycle"].contains(&self.intent.as_str())
            && (1..=30_000).contains(&self.changes.len())
            && self.changes.iter().all(|c| {
                (3..=4).contains(&c.path.len())
                    && ["workspace", "folder", "session"].contains(&c.path[0].as_str())
                    && c.path.iter().all(|p| !p.is_empty() && p.len() <= 4096)
                    && c.legacy_time.is_none_or(f64::is_finite)
                    && c.value.as_ref().is_none_or(|v| {
                        STANDARD.decode(v).is_ok_and(|data| {
                            data.len() <= 1_048_576
                                && (c.path.last().map(String::as_str) != Some("position")
                                    || serde_json::from_slice::<String>(&data).is_ok_and(|p| {
                                        !p.is_empty()
                                            && p.len() <= 16384
                                            && p.bytes().all(|c| c.is_ascii_alphanumeric())
                                    }))
                        })
                    })
            })
    }
    pub(crate) fn priority(&self) -> u8 {
        match self.intent.as_str() {
            "observe" => 0,
            "seed" => 1,
            _ => 2,
        }
    }
    pub(crate) fn stamp(&self) -> (i64, &str, &str) {
        (self.counter, &self.actor, &self.id)
    }
}

pub fn domain(path: &[String]) -> Vec<String> {
    let mut key = path.to_vec();
    if path.len() == 3
        && ((path[0] == "session"
            && ["workspace", "folder", "order", "temporary", "position"]
                .contains(&path[2].as_str()))
            || (path[0] == "folder"
                && ["workspace", "parent", "order", "position"].contains(&path[2].as_str())))
    {
        key[2] = "placement".into();
    }
    key
}

pub(crate) fn is_true(value: &Option<String>) -> bool {
    value.as_deref() == Some("dHJ1ZQ==")
}

#[derive(Clone)]
struct Candidate<'a> {
    // A seed/checkpoint may contain 30,000 changes. Each conflict domain only
    // needs the immutable stamp, never another copy of the entire operation.
    op: &'a Operation,
    changes: Vec<Change>,
}
impl Candidate<'_> {
    fn precedes(&self, other: &Self) -> bool {
        if self.op.priority() != other.op.priority() {
            return self.op.priority() < other.op.priority();
        }
        if self.op.intent == "seed" {
            let time = |c: &Self| {
                c.changes
                    .iter()
                    .map(|c| c.legacy_time.unwrap_or(0.))
                    .fold(f64::NEG_INFINITY, f64::max)
            };
            if time(self) != time(other) {
                return time(self) < time(other);
            }
            let writer = |c: &Self| {
                c.changes
                    .iter()
                    .map(|c| c.legacy_writer.clone().unwrap_or_default())
                    .max()
                    .unwrap_or_default()
            };
            if writer(self) != writer(other) {
                return writer(self) < writer(other);
            }
        }
        self.op.stamp() < other.op.stamp()
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Register {
    pub value: Option<String>,
    pub counter: i64,
    pub actor: String,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct Projection {
    /// Every winning register, including tombstones and reversible archive facts.
    pub registers: BTreeMap<String, Register>,
    /// Visible business values. Consumers may materialize platform-specific read caches.
    pub fields: BTreeMap<String, String>,
    pub visible: BTreeMap<String, Register>,
    pub deleted: BTreeSet<Vec<String>>,
}

pub fn project(operations: &[Operation], aliases: &BTreeMap<String, String>) -> Projection {
    let mut winners: BTreeMap<Vec<String>, Candidate<'_>> = BTreeMap::new();
    let mut deleted = BTreeSet::new();
    for original in operations.iter().filter(|o| o.valid()) {
        let mut groups: BTreeMap<Vec<String>, Vec<Change>> = BTreeMap::new();
        for original_change in &original.changes {
            let mut c = original_change.clone();
            if c.path[0] == "session" {
                if let Some((host, raw)) = c.path[1].split_once('/') {
                    if let Some(resolved) =
                        host.strip_prefix("remote:").and_then(|h| aliases.get(h))
                    {
                        c.path[1] = format!("{resolved}/{raw}");
                    }
                }
            } else if c.path.len() == 4 && c.path[2] == "cwd" {
                let machine = c.path[3].trim_start_matches('@');
                c.path[3] = machine
                    .strip_prefix("remote:")
                    .and_then(|h| aliases.get(h))
                    .map_or_else(|| machine.to_string(), Clone::clone);
            }
            if c.path.last().map(String::as_str) == Some("deleted") && is_true(&c.value) {
                deleted.insert(c.path[..2].to_vec());
            }
            groups.entry(domain(&c.path)).or_default().push(c);
        }
        for (key, changes) in groups {
            let candidate = Candidate {
                op: original,
                changes,
            };
            if winners
                .get(&key)
                .is_none_or(|prior| prior.precedes(&candidate))
            {
                winners.insert(key, candidate);
            }
        }
    }
    let mut registers = BTreeMap::new();
    let mut archived = BTreeSet::new();
    for candidate in winners.values() {
        for c in &candidate.changes {
            if c.path.len() == 3
                && c.path[0] == "session"
                && c.path[2] == "archived"
                && is_true(&c.value)
            {
                archived.insert(c.path[1].clone());
            }
            registers.insert(
                serde_json::to_string(&c.path).unwrap(),
                Register {
                    value: c.value.clone(),
                    counter: candidate.op.counter,
                    actor: candidate.op.actor.clone(),
                },
            );
        }
    }
    let visible: BTreeMap<_, _> = registers
        .iter()
        .filter_map(|(key, register)| {
            let path: Vec<String> = serde_json::from_str(key).unwrap();
            if deleted.contains(&path[..2])
                || (path[0] == "session" && archived.contains(&path[1]))
                || ["deleted", "archived"].contains(&path.last().unwrap().as_str())
            {
                return None;
            }
            Some((key.clone(), register.clone()))
        })
        .collect();
    let fields = visible
        .iter()
        .filter_map(|(key, register)| {
            register
                .value
                .as_ref()
                .map(|value| (key.clone(), value.clone()))
        })
        .collect();
    Projection {
        registers,
        fields,
        visible,
        deleted,
    }
}

pub fn checkpoint_basis(operations: &[Operation]) -> BTreeSet<String> {
    checkpoint_basis_excluding(operations, &BTreeSet::new())
}

pub fn checkpoint_basis_excluding(
    operations: &[Operation],
    extra_inactive_sessions: &BTreeSet<String>,
) -> BTreeSet<String> {
    let mut inactive_sessions: BTreeSet<String> = extra_inactive_sessions.clone();
    let mut archived_winners: BTreeMap<String, (OwnedCandidate, bool)> = BTreeMap::new();
    for op in operations {
        if !op.valid() {
            continue;
        }
        let mut archived_groups: BTreeMap<String, Vec<Change>> = BTreeMap::new();
        for c in &op.changes {
            if c.path.len() == 3 && c.path[0] == "session" {
                if c.path[2] == "deleted" && is_true(&c.value) {
                    inactive_sessions.insert(c.path[1].clone());
                } else if c.path[2] == "archived" {
                    archived_groups
                        .entry(c.path[1].clone())
                        .or_default()
                        .push(c.clone());
                }
            }
        }
        for (sid, changes) in archived_groups {
            let val = changes.last().is_some_and(|c| is_true(&c.value));
            let cand = OwnedCandidate::new(op, changes);
            if archived_winners
                .get(&sid)
                .is_none_or(|(prior, _)| prior.precedes(&cand))
            {
                archived_winners.insert(sid, (cand, val));
            }
        }
    }
    for (sid, (_, is_archived)) in &archived_winners {
        if *is_archived {
            inactive_sessions.insert(sid.clone());
        }
    }

    let mut keep = BTreeSet::new();
    let mut winners: BTreeMap<Vec<String>, &Operation> = BTreeMap::new();
    let mut facts: BTreeMap<Vec<String>, &Operation> = BTreeMap::new();
    let mut clock: Option<&Operation> = None;
    for op in operations {
        if !op.valid() {
            keep.insert(op.id.clone());
            continue;
        }
        if op.intent == "seed" {
            let touches_live = op.changes.iter().any(|c| {
                c.path[0] != "session"
                    || (c.path.len() >= 2 && !inactive_sessions.contains(&c.path[1]))
            });
            if touches_live {
                keep.insert(op.id.clone());
            }
        }
        if clock.is_none_or(|prior| prior.stamp() < op.stamp()) {
            clock = Some(op);
        }
        for c in &op.changes {
            if c.path[0] == "session" {
                if c.path.len() >= 2 && inactive_sessions.contains(&c.path[1]) {
                    continue;
                }
                if c.path.len() == 3 && (c.path[2] == "archived" || c.path[2] == "deleted") {
                    continue;
                }
            }
            let key = domain(&c.path);
            if winners
                .get(&key)
                .is_none_or(|prior| (prior.priority(), prior.stamp()) < (op.priority(), op.stamp()))
            {
                winners.insert(key, op);
            }
            if c.path[0] != "session" && c.path.last().unwrap() == "deleted" && is_true(&c.value) {
                let key = vec![c.path[0].clone(), c.path[1].clone(), "deleted".into()];
                if facts
                    .get(&key)
                    .is_none_or(|prior| prior.stamp() < op.stamp())
                {
                    facts.insert(key, op);
                }
            }
        }
    }
    keep.extend(winners.values().chain(facts.values()).map(|o| o.id.clone()));
    if let Some(op) = clock {
        keep.insert(op.id.clone());
    }
    keep
}

pub fn between(lower: Option<&str>, upper: Option<&str>) -> Result<String> {
    const ALPHABET: &[u8] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
    for value in [lower, upper].into_iter().flatten() {
        anyhow::ensure!(
            value.len() <= 16384 && value.bytes().all(|c| c.is_ascii_alphanumeric()),
            "invalid position"
        );
    }
    if lower.zip(upper).is_some_and(|(a, b)| a >= b) {
        return Ok(format!("{}V", lower.unwrap()));
    }
    let a = lower.unwrap_or_default().as_bytes();
    let b = upper.map(str::as_bytes);
    let mut prefix = String::new();
    let mut index = 0;
    let mut bounded = b.is_some();
    loop {
        let l = a
            .get(index)
            .map_or(0, |c| ALPHABET.iter().position(|v| v == c).unwrap());
        let r = if bounded {
            b.and_then(|b| b.get(index))
                .map_or(62, |c| ALPHABET.iter().position(|v| v == c).unwrap())
        } else {
            62
        };
        if r > l + 1 {
            prefix.push(ALPHABET[(l + r) / 2] as char);
            return Ok(prefix);
        }
        prefix.push(ALPHABET[l] as char);
        if l < r {
            bounded = false;
        }
        index += 1;
    }
}

fn field(id: &[String], name: &str) -> Vec<String> {
    let mut p = id.to_vec();
    p.push(name.into());
    p
}
fn owner(fields: &Fields, id: &[String]) -> String {
    [
        "workspace",
        if id[0] == "session" {
            "folder"
        } else {
            "parent"
        },
    ]
    .iter()
    .map(|p| fields.get(&key(&field(id, p))).cloned().unwrap_or_default())
    .collect::<Vec<_>>()
    .join(":")
}
fn groups(fields: &Fields) -> BTreeMap<String, Vec<Vec<String>>> {
    let mut groups: BTreeMap<String, Vec<(i64, String, Vec<String>)>> = BTreeMap::new();
    for k in fields.keys() {
        let Ok(path) = serde_json::from_str::<Vec<String>>(k) else {
            continue;
        };
        if path.len() == 3
            && ["session", "folder"].contains(&path[0].as_str())
            && path[2] == "workspace"
        {
            let id = path[..2].to_vec();
            let order = decoded(fields, &field(&id, "order"))
                .and_then(|v| v.as_i64())
                .unwrap_or(1_048_575);
            groups
                .entry(owner(fields, &id))
                .or_default()
                .push((order, id.join("/"), id));
        }
    }
    groups
        .into_iter()
        .map(|(key, mut rows)| {
            rows.sort();
            (key, rows.into_iter().map(|(_, _, id)| id).collect())
        })
        .collect()
}

/// Earliest longest unchanged subsequence, matching the native migration's tie rule.
pub fn stationary(before: &[Vec<String>], after: &[Vec<String>]) -> BTreeSet<Vec<String>> {
    let indices: BTreeMap<_, _> = before.iter().enumerate().map(|(at, id)| (id, at)).collect();
    let pairs: Vec<_> = after
        .iter()
        .filter_map(|id| indices.get(id).map(|at| (id, *at)))
        .collect();
    let mut tree: Vec<Option<usize>> = vec![None; before.len() + 1];
    let mut lengths = vec![0; pairs.len()];
    let mut previous = vec![None; pairs.len()];
    let better = |a: Option<usize>, b: Option<usize>, lengths: &[usize]| match (a, b) {
        (None, _) => b,
        (_, None) => a,
        (Some(a), Some(b)) => Some(if lengths[a] == lengths[b] {
            a.min(b)
        } else if lengths[a] > lengths[b] {
            a
        } else {
            b
        }),
    };
    let mut best = None;
    for (at, (_, index)) in pairs.iter().enumerate() {
        let mut prefix = *index;
        let mut prior = None;
        while prefix > 0 {
            prior = better(prior, tree[prefix], &lengths);
            prefix -= prefix & prefix.wrapping_neg();
        }
        previous[at] = prior;
        lengths[at] = prior.map_or(1, |p| lengths[p] + 1);
        let mut position = index + 1;
        while position < tree.len() {
            tree[position] = better(tree[position], Some(at), &lengths);
            position += position & position.wrapping_neg();
        }
        best = better(best, Some(at), &lengths);
    }
    let mut stable = BTreeSet::new();
    while let Some(at) = best {
        stable.insert(pairs[at].0.clone());
        best = previous[at];
    }
    stable
}

#[derive(Deserialize)]
pub struct Edit {
    pub old: Fields,
    pub new: Fields,
    pub current: Fields,
    pub actor: String,
    pub counter: i64,
    #[serde(default = "edit_intent")]
    pub intent: String,
    #[serde(default)]
    pub placing: BTreeSet<String>,
    #[serde(default)]
    pub removing: BTreeSet<String>,
    #[serde(default)]
    pub moving: BTreeSet<Vec<String>>,
}
fn edit_intent() -> String {
    "edit".into()
}
pub fn edit(input: Edit) -> Result<Option<Operation>> {
    let Edit {
        old,
        new,
        current,
        actor,
        counter,
        intent,
        placing,
        removing,
        moving,
    } = input;
    edit_with_current(
        old, new, &current, actor, counter, intent, placing, removing, moving,
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn edit_with_current(
    old: Fields,
    new: Fields,
    current: &Fields,
    actor: String,
    counter: i64,
    intent: String,
    placing: BTreeSet<String>,
    removing: BTreeSet<String>,
    moving: BTreeSet<Vec<String>>,
) -> Result<Option<Operation>> {
    if old == new && placing.is_empty() && removing.is_empty() && moving.is_empty() {
        return Ok(None);
    }
    anyhow::ensure!((0..i64::MAX).contains(&counter), "invalid logical clock");
    let mut changes: BTreeMap<String, Change> = BTreeMap::new();
    fn put(changes: &mut BTreeMap<String, Change>, path: Vec<String>, value: Option<String>) {
        changes.insert(
            key(&path),
            Change {
                path,
                value,
                legacy_time: None,
                legacy_writer: None,
            },
        );
    }
    let mut placement: BTreeSet<Vec<String>> = placing
        .iter()
        .map(|id| vec!["session".into(), id.clone()])
        .collect();
    for k in old.keys().chain(new.keys()).collect::<BTreeSet<_>>() {
        if old.get(k) == new.get(k) {
            continue;
        }
        let path: Vec<String> = serde_json::from_str(k)?;
        anyhow::ensure!((3..=4).contains(&path.len()), "invalid projection path");
        let node = &path[..2];
        if path[0] == "session" && !new.contains_key(&key(&field(node, "workspace"))) {
            continue;
        }
        if path.len() == 3
            && ["workspace", "folder"].contains(&path[0].as_str())
            && path[2] == "name"
            && !new.contains_key(k)
        {
            put(
                &mut changes,
                field(node, "deleted"),
                Some(value(&true.into())),
            );
            continue;
        }
        if domain(&path) != path {
            if path.last().unwrap() != "order" {
                placement.insert(node.to_vec());
            }
        } else {
            put(&mut changes, path, new.get(k).cloned());
        }
    }
    for id in removing {
        put(
            &mut changes,
            vec!["session".into(), id, "deleted".into()],
            Some(value(&true.into())),
        );
    }
    let before = groups(&old);
    for (group, after) in groups(&new) {
        let existing = before.get(&group).cloned().unwrap_or_default();
        let stable = stationary(&existing, &after);
        let explicit: BTreeSet<_> = after
            .iter()
            .filter(|id| placing.contains(&id[1]) || moving.contains(*id))
            .cloned()
            .collect();
        let changed: BTreeSet<_> = after
            .iter()
            .filter(|id| {
                (if explicit.is_empty() {
                    !stable.contains(*id)
                } else {
                    explicit.contains(*id)
                }) || (placement.contains(*id) && owner(&old, id) != owner(&new, id))
            })
            .cloned()
            .collect();
        if changed.is_empty() {
            continue;
        }
        let moving: BTreeSet<_> = if existing.is_empty() {
            after.iter().cloned().collect()
        } else {
            changed
        };
        let mut positions: BTreeMap<Vec<String>, String> = BTreeMap::new();
        for node in after.iter().filter(|id| !moving.contains(*id)) {
            if let Some(p) = decoded(current, &field(node, "position"))
                .and_then(|v| v.as_str().map(str::to_string))
            {
                positions.insert(node.clone(), p);
            }
        }
        for (at, node) in after
            .iter()
            .enumerate()
            .filter(|(_, id)| moving.contains(*id))
        {
            let left = at.checked_sub(1).and_then(|at| positions.get(&after[at]));
            let right = after[at + 1..].iter().find_map(|id| positions.get(id));
            let suffix = hash(format!("{actor}:{counter}:{}", node.join("/")).as_bytes());
            let position = format!(
                "{}V{}",
                between(left.map(String::as_str), right.map(String::as_str))?,
                &suffix[..20]
            );
            positions.insert(node.clone(), position);
            placement.insert(node.clone());
        }
        for node in moving {
            if let Some(p) = positions.get(&node) {
                put(
                    &mut changes,
                    field(&node, "position"),
                    Some(value(&p.clone().into())),
                );
            }
        }
    }
    for node in placement {
        if !new.contains_key(&key(&field(&node, "workspace"))) {
            continue;
        }
        let fields = if node[0] == "session" {
            &["workspace", "folder", "order", "temporary", "position"][..]
        } else {
            &["workspace", "parent", "order", "position"][..]
        };
        for name in fields {
            let path = field(&node, name);
            let k = key(&path);
            if !changes.contains_key(&k) {
                put(
                    &mut changes,
                    path,
                    if *name == "position" {
                        current.get(&k)
                    } else {
                        new.get(&k)
                    }
                    .cloned(),
                );
            }
        }
    }
    if changes.is_empty() {
        return Ok(None);
    }
    let op = Operation {
        kind: "workspace-operation-v1".into(),
        id: id(),
        actor,
        counter: if intent == "observe" { 0 } else { counter },
        intent,
        changes: changes.into_values().collect(),
    };
    anyhow::ensure!(op.valid(), "invalid generated operation");
    Ok(Some(op))
}

#[derive(Deserialize)]
pub struct LegacyField {
    pub value: Option<String>,
    pub time: f64,
    pub writer: String,
}

pub fn seed(
    legacy: BTreeMap<String, LegacyField>,
    local: Fields,
    domains: BTreeSet<Vec<String>>,
) -> Result<Option<Operation>> {
    let mut changes = Vec::new();
    for (k, f) in legacy {
        let path: Vec<String> = serde_json::from_str(&k)?;
        if !domains.contains(&domain(&path)) {
            changes.push(Change {
                path,
                value: f.value,
                legacy_time: Some(f.time),
                legacy_writer: Some(f.writer),
            });
        }
    }
    let mut present: BTreeSet<_> = changes.iter().map(|c| key(&c.path)).collect();
    for (k, v) in local {
        let path: Vec<String> = serde_json::from_str(&k)?;
        if !domains.contains(&domain(&path)) && present.insert(k) {
            changes.push(Change {
                path,
                value: Some(v),
                legacy_time: None,
                legacy_writer: None,
            });
        }
    }
    let values: Fields = changes
        .iter()
        .filter_map(|c| c.value.clone().map(|v| (key(&c.path), v)))
        .collect();
    let mut positions = Vec::new();
    for c in &changes {
        if c.path.len() != 3
            || !["folder", "session"].contains(&c.path[0].as_str())
            || c.path[2] != "workspace"
            || c.value.is_none()
        {
            continue;
        }
        let node = &c.path[..2];
        let order = decoded(&values, &field(node, "order"))
            .and_then(|v| v.as_i64())
            .unwrap_or(if node[0] == "folder" { 0 } else { 1_048_575 });
        let parent = decoded(
            &values,
            &field(
                node,
                if node[0] == "folder" {
                    "parent"
                } else {
                    "folder"
                },
            ),
        )
        .and_then(|v| v.as_str().map(str::to_string));
        let workspace = decoded(&values, &c.path).and_then(|v| v.as_str().map(str::to_string));
        let container = parent
            .map(|p| vec!["folder".into(), p, "merged".into()])
            .or_else(|| workspace.map(|w| vec!["workspace".into(), w, "merged".into()]));
        let merged = container
            .and_then(|p| decoded(&values, &p))
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let rank = order
            .max(0)
            .checked_add(if merged || node[0] == "folder" {
                0
            } else {
                2_097_152
            })
            .ok_or_else(|| anyhow::anyhow!("legacy position overflow"))?;
        let suffix = hash(node.join("/").as_bytes());
        let position = format!("M{rank:016x}V{}", &suffix[..16]);
        positions.push(Change {
            path: field(node, "position"),
            value: Some(value(&position.into())),
            legacy_time: c.legacy_time,
            legacy_writer: None,
        });
    }
    changes.extend(positions);
    if changes.is_empty() {
        return Ok(None);
    }
    let encoded = serde_json::to_vec(&serde_json::to_value(&changes)?)?;
    Ok(Some(Operation {
        kind: "workspace-operation-v1".into(),
        id: format!("seed-{}", hash(&encoded)),
        actor: "legacy".into(),
        counter: 0,
        intent: "seed".into(),
        changes,
    }))
}

pub fn redundant_observations(operations: &[Operation]) -> BTreeMap<String, String> {
    let mut groups: BTreeMap<String, Vec<&str>> = BTreeMap::new();
    for op in operations
        .iter()
        .filter(|op| op.valid() && op.intent == "observe")
    {
        let content = serde_json::to_string(
            &serde_json::json!({"actor":op.actor,"counter":op.counter,"changes":op.changes}),
        )
        .unwrap();
        groups.entry(content).or_default().push(&op.id);
    }
    let mut result = BTreeMap::new();
    for ids in groups.values() {
        if let Some(keep) = ids.iter().max() {
            for id in ids.iter().filter(|id| *id != keep) {
                result.insert(id.to_string(), keep.to_string());
            }
        }
    }
    result
}

/// History availability and UI projection use exactly the same lifecycle winners.
pub fn inactive_from_projection(projected: &Projection) -> BTreeSet<String> {
    let mut ids: BTreeSet<String> = projected
        .deleted
        .iter()
        .filter(|p| p[0] == "session")
        .map(|p| p[1].clone())
        .collect();
    for (key, register) in &projected.registers {
        if let Ok(path) = serde_json::from_str::<Vec<String>>(key) {
            if path.len() == 3
                && path[0] == "session"
                && path[2] == "archived"
                && is_true(&register.value)
            {
                ids.insert(path[1].clone());
            }
        }
    }
    ids
}

/// History availability and UI projection use exactly the same lifecycle winners.
pub fn inactive(ops: &[Operation], aliases: &BTreeMap<String, String>) -> BTreeSet<String> {
    inactive_from_projection(&project(ops, aliases))
}

/// Monotonic incremental tracker for `checkpoint_basis`, avoiding O(N) replay
/// and base64 re-validation on every single operation insert.
#[derive(Clone, Default, Debug)]
pub struct BasisTracker {
    invalid: BTreeSet<String>,
    seeds: BTreeSet<String>,
    clock: Option<(i64, String, String)>,
    winners: BTreeMap<Vec<String>, (u8, i64, String, String)>,
    facts: BTreeMap<Vec<String>, (i64, String, String)>,
    refcounts: BTreeMap<String, usize>,
}

impl BasisTracker {
    fn inc(&mut self, id: &str) {
        *self.refcounts.entry(id.to_string()).or_insert(0) += 1;
    }

    fn dec(&mut self, id: &str) {
        if let Some(count) = self.refcounts.get_mut(id) {
            if *count <= 1 {
                self.refcounts.remove(id);
            } else {
                *count -= 1;
            }
        }
    }

    pub fn insert(&mut self, op: &Operation, valid: bool) {
        if !valid {
            if self.invalid.insert(op.id.clone()) {
                self.inc(&op.id);
            }
            return;
        }
        if op.intent == "seed" && self.seeds.insert(op.id.clone()) {
            self.inc(&op.id);
        }
        let op_clock = (op.counter, op.actor.as_str(), op.id.as_str());
        if self
            .clock
            .as_ref()
            .is_none_or(|prior| (prior.0, prior.1.as_str(), prior.2.as_str()) < op_clock)
        {
            if let Some(prev) = self
                .clock
                .replace((op.counter, op.actor.clone(), op.id.clone()))
            {
                self.dec(&prev.2);
            }
            self.inc(&op.id);
        }
        let op_rank = (op.priority(), op.counter, op.actor.as_str(), op.id.as_str());
        for c in &op.changes {
            let key = domain(&c.path);
            if self.winners.get(&key).is_none_or(|prior| {
                (prior.0, prior.1, prior.2.as_str(), prior.3.as_str()) < op_rank
            }) {
                if let Some(prev) = self.winners.insert(
                    key,
                    (op.priority(), op.counter, op.actor.clone(), op.id.clone()),
                ) {
                    self.dec(&prev.3);
                }
                self.inc(&op.id);
            }
            if (c.path.last().unwrap() == "deleted" && is_true(&c.value))
                || (c.path.len() == 3 && c.path[0] == "session" && c.path[2] == "archived")
            {
                let fact_key = if c.path.last().unwrap() == "deleted" {
                    vec![c.path[0].clone(), c.path[1].clone(), "deleted".into()]
                } else {
                    c.path.clone()
                };
                if self
                    .facts
                    .get(&fact_key)
                    .is_none_or(|prior| (prior.0, prior.1.as_str(), prior.2.as_str()) < op_clock)
                {
                    if let Some(prev) = self
                        .facts
                        .insert(fact_key, (op.counter, op.actor.clone(), op.id.clone()))
                    {
                        self.dec(&prev.2);
                    }
                    self.inc(&op.id);
                }
            }
        }
    }

    pub fn ids(&self) -> BTreeSet<String> {
        self.refcounts.keys().cloned().collect()
    }

    pub fn refcounts(&self) -> &BTreeMap<String, usize> {
        &self.refcounts
    }

    /// Computes delta refcounts for `extra` operations without mutating or cloning
    /// the base `winners`/`facts` maps.
    pub fn delta_refcounts(&self, extra: &[(&Operation, bool)]) -> BTreeMap<String, isize> {
        let mut delta: BTreeMap<String, isize> = BTreeMap::new();
        let mut extra_invalid: BTreeSet<&str> = BTreeSet::new();
        let mut extra_seeds: BTreeSet<&str> = BTreeSet::new();
        let mut delta_clock: Option<(i64, &str, &str)> = None;
        let mut delta_winners: BTreeMap<Vec<String>, (u8, i64, &str, &str)> = BTreeMap::new();
        let mut delta_facts: BTreeMap<Vec<String>, (i64, &str, &str)> = BTreeMap::new();

        for &(op, valid) in extra {
            if !valid {
                if !self.invalid.contains(&op.id) && extra_invalid.insert(op.id.as_str()) {
                    *delta.entry(op.id.clone()).or_insert(0) += 1;
                }
                continue;
            }
            if op.intent == "seed"
                && !self.seeds.contains(&op.id)
                && extra_seeds.insert(op.id.as_str())
            {
                *delta.entry(op.id.clone()).or_insert(0) += 1;
            }
            let op_clock = (op.counter, op.actor.as_str(), op.id.as_str());
            let cur_clock = delta_clock.or_else(|| {
                self.clock
                    .as_ref()
                    .map(|c| (c.0, c.1.as_str(), c.2.as_str()))
            });
            if cur_clock.is_none_or(|prior| prior < op_clock) {
                if let Some(prev) = cur_clock {
                    *delta.entry(prev.2.to_string()).or_insert(0) -= 1;
                }
                *delta.entry(op.id.clone()).or_insert(0) += 1;
                delta_clock = Some(op_clock);
            }
            let op_rank = (op.priority(), op.counter, op.actor.as_str(), op.id.as_str());
            for c in &op.changes {
                let key = domain(&c.path);
                let cur_winner = delta_winners.get(&key).copied().or_else(|| {
                    self.winners
                        .get(&key)
                        .map(|w| (w.0, w.1, w.2.as_str(), w.3.as_str()))
                });
                if cur_winner.is_none_or(|prior| prior < op_rank) {
                    if let Some(prev) = cur_winner {
                        *delta.entry(prev.3.to_string()).or_insert(0) -= 1;
                    }
                    *delta.entry(op.id.clone()).or_insert(0) += 1;
                    delta_winners.insert(key, op_rank);
                }
                if (c.path.last().unwrap() == "deleted" && is_true(&c.value))
                    || (c.path.len() == 3 && c.path[0] == "session" && c.path[2] == "archived")
                {
                    let fact_key = if c.path.last().unwrap() == "deleted" {
                        vec![c.path[0].clone(), c.path[1].clone(), "deleted".into()]
                    } else {
                        c.path.clone()
                    };
                    let cur_fact = delta_facts.get(&fact_key).copied().or_else(|| {
                        self.facts
                            .get(&fact_key)
                            .map(|f| (f.0, f.1.as_str(), f.2.as_str()))
                    });
                    if cur_fact.is_none_or(|prior| prior < op_clock) {
                        if let Some(prev) = cur_fact {
                            *delta.entry(prev.2.to_string()).or_insert(0) -= 1;
                        }
                        *delta.entry(op.id.clone()).or_insert(0) += 1;
                        delta_facts.insert(fact_key, op_clock);
                    }
                }
            }
        }
        delta
    }

    pub fn ids_with_extra(&self, extra: &[(&Operation, bool)]) -> BTreeSet<String> {
        if extra.is_empty() {
            return self.ids();
        }
        let delta = self.delta_refcounts(extra);
        let mut keep = BTreeSet::new();
        for (id, &count) in &self.refcounts {
            let adj = delta.get(id).copied().unwrap_or(0);
            if (count as isize) + adj > 0 {
                keep.insert(id.clone());
            }
        }
        for (id, &adj) in &delta {
            if !self.refcounts.contains_key(id) && adj > 0 {
                keep.insert(id.clone());
            }
        }
        keep
    }
}

#[derive(Clone, Debug)]
struct OwnedCandidate {
    priority: u8,
    is_seed: bool,
    seed_max_time: f64,
    seed_max_writer: String,
    counter: i64,
    actor: String,
    id: String,
    changes: Vec<Change>,
}

impl OwnedCandidate {
    fn new(op: &Operation, changes: Vec<Change>) -> Self {
        let is_seed = op.intent == "seed";
        let (seed_max_time, seed_max_writer) = if is_seed {
            let time = changes
                .iter()
                .map(|c| c.legacy_time.unwrap_or(0.))
                .fold(f64::NEG_INFINITY, f64::max);
            let writer = changes
                .iter()
                .map(|c| c.legacy_writer.clone().unwrap_or_default())
                .max()
                .unwrap_or_default();
            (time, writer)
        } else {
            (0.0, String::new())
        };
        Self {
            priority: op.priority(),
            is_seed,
            seed_max_time,
            seed_max_writer,
            counter: op.counter,
            actor: op.actor.clone(),
            id: op.id.clone(),
            changes,
        }
    }

    fn precedes(&self, other: &Self) -> bool {
        if self.priority != other.priority {
            return self.priority < other.priority;
        }
        if self.is_seed {
            if self.seed_max_time != other.seed_max_time {
                return self.seed_max_time < other.seed_max_time;
            }
            if self.seed_max_writer != other.seed_max_writer {
                return self.seed_max_writer < other.seed_max_writer;
            }
        }
        (self.counter, self.actor.as_str(), self.id.as_str())
            < (other.counter, other.actor.as_str(), other.id.as_str())
    }
}

/// Monotonic incremental reducer matching `operations::project` and `operations::inactive`
/// bit-for-bit under arbitrary operation insertions for a fixed `aliases` map.
#[derive(Clone, Debug)]
pub struct ProjectionState {
    pub aliases: BTreeMap<String, String>,
    winners: BTreeMap<Vec<String>, OwnedCandidate>,
    pub deleted: BTreeSet<Vec<String>>,
    deleted_pairs: BTreeSet<(String, String)>,
    archived: BTreeSet<String>,
    pub registers: BTreeMap<String, Register>,
    pub visible: BTreeMap<String, Register>,
    pub fields: BTreeMap<String, String>,
    pub inactive: BTreeSet<String>,
    /// Non-lifecycle (`deleted`/`archived`) register keys grouped by `(kind, id)`.
    node_keys: BTreeMap<(String, String), BTreeSet<String>>,
}

impl ProjectionState {
    pub fn new(aliases: BTreeMap<String, String>) -> Self {
        Self {
            aliases,
            winners: BTreeMap::new(),
            deleted: BTreeSet::new(),
            deleted_pairs: BTreeSet::new(),
            archived: BTreeSet::new(),
            registers: BTreeMap::new(),
            visible: BTreeMap::new(),
            fields: BTreeMap::new(),
            inactive: BTreeSet::new(),
            node_keys: BTreeMap::new(),
        }
    }

    fn is_lifecycle_field(path: &[String]) -> bool {
        path.last()
            .is_some_and(|f| f == "deleted" || f == "archived")
    }

    fn node_is_hidden(&self, kind: &str, id: &str) -> bool {
        // Check `deleted_pairs` without allocating a `Vec<String>` when possible;
        // `deleted_pairs` stores `(kind, id)` pairs.
        self.deleted_pairs.contains(&(kind.to_string(), id.to_string()))
            || (kind == "session" && self.archived.contains(id))
    }

    pub fn insert(&mut self, op: &Operation, valid: bool) {
        if !valid {
            return;
        }
        let mut groups: BTreeMap<Vec<String>, Vec<Change>> = BTreeMap::new();
        for original_change in &op.changes {
            let mut c = original_change.clone();
            if c.path[0] == "session" {
                if let Some((host, raw)) = c.path[1].split_once('/') {
                    if let Some(resolved) = host
                        .strip_prefix("remote:")
                        .and_then(|h| self.aliases.get(h))
                    {
                        c.path[1] = format!("{resolved}/{raw}");
                    }
                }
            } else if c.path.len() == 4 && c.path[2] == "cwd" {
                let machine = c.path[3].trim_start_matches('@');
                c.path[3] = machine
                    .strip_prefix("remote:")
                    .and_then(|h| self.aliases.get(h))
                    .map_or_else(|| machine.to_string(), Clone::clone);
            }
            if c.path.last().map(String::as_str) == Some("deleted") && is_true(&c.value) {
                let node = c.path[..2].to_vec();
                if self.deleted.insert(node.clone()) {
                    let pair = (node[0].clone(), node[1].clone());
                    self.deleted_pairs.insert(pair.clone());
                    if let Some(keys) = self.node_keys.get(&pair) {
                        for k in keys {
                            self.visible.remove(k);
                            self.fields.remove(k);
                        }
                    }
                    if node[0] == "session" {
                        self.inactive.insert(node[1].clone());
                    }
                }
            }
            groups.entry(domain(&c.path)).or_default().push(c);
        }
        for (domain_key, changes) in groups {
            let candidate = OwnedCandidate::new(op, changes);
            if !self
                .winners
                .get(&domain_key)
                .is_none_or(|prior| prior.precedes(&candidate))
            {
                continue;
            }
            let archived_session: Option<String> = if domain_key.len() == 3
                && domain_key[0] == "session"
                && domain_key[2] == "archived"
            {
                Some(domain_key[1].clone())
            } else {
                None
            };
            let was_archived = archived_session
                .as_ref()
                .is_some_and(|sid| self.archived.contains(sid));

            // Remove old winning registers for this domain first.
            if let Some(old_winner) = self.winners.remove(&domain_key) {
                for c in &old_winner.changes {
                    let k = key(&c.path);
                    self.registers.remove(&k);
                    self.visible.remove(&k);
                    self.fields.remove(&k);
                    if !Self::is_lifecycle_field(&c.path) {
                        let nk = (c.path[0].clone(), c.path[1].clone());
                        if let Some(set) = self.node_keys.get_mut(&nk) {
                            set.remove(&k);
                            if set.is_empty() {
                                self.node_keys.remove(&nk);
                            }
                        }
                    }
                }
            }

            // Apply the new winner's registers before moving `candidate` into `self.winners`.
            let mut now_archived_any = false;
            let mut last_archived_true = false;
            for c in &candidate.changes {
                let k = key(&c.path);
                let register = Register {
                    value: c.value.clone(),
                    counter: candidate.counter,
                    actor: candidate.actor.clone(),
                };
                if c.path.len() == 3 && c.path[0] == "session" && c.path[2] == "archived" {
                    let t = is_true(&c.value);
                    if t {
                        now_archived_any = true;
                    }
                    last_archived_true = t;
                }
                let lifecycle = Self::is_lifecycle_field(&c.path);
                let hidden = lifecycle || self.node_is_hidden(&c.path[0], &c.path[1]);
                if !lifecycle {
                    self.node_keys
                        .entry((c.path[0].clone(), c.path[1].clone()))
                        .or_default()
                        .insert(k.clone());
                }
                if !hidden {
                    if let Some(val) = &register.value {
                        self.fields.insert(k.clone(), val.clone());
                    } else {
                        self.fields.remove(&k);
                    }
                    self.visible.insert(k.clone(), register.clone());
                } else {
                    self.visible.remove(&k);
                    self.fields.remove(&k);
                }
                self.registers.insert(k, register);
            }
            self.winners.insert(domain_key, candidate);

            // Handle reversible archive visibility and inactivity transitions.
            if let Some(sid) = archived_session {
                let deleted_session = self
                    .deleted_pairs
                    .contains(&("session".to_string(), sid.clone()));
                if now_archived_any && !was_archived {
                    self.archived.insert(sid.clone());
                    if let Some(keys) = self.node_keys.get(&("session".to_string(), sid.clone())) {
                        for k in keys {
                            self.visible.remove(k);
                            self.fields.remove(k);
                        }
                    }
                } else if !now_archived_any && was_archived {
                    self.archived.remove(&sid);
                    if !deleted_session {
                        if let Some(keys) =
                            self.node_keys.get(&("session".to_string(), sid.clone()))
                        {
                            for k in keys {
                                if let Some(reg) = self.registers.get(k) {
                                    self.visible.insert(k.clone(), reg.clone());
                                    if let Some(val) = &reg.value {
                                        self.fields.insert(k.clone(), val.clone());
                                    }
                                }
                            }
                        }
                    }
                }
                if deleted_session || last_archived_true {
                    self.inactive.insert(sid);
                } else {
                    self.inactive.remove(&sid);
                }
            }
        }
    }

    pub fn to_projection(&self) -> Projection {
        Projection {
            registers: self.registers.clone(),
            fields: self.fields.clone(),
            visible: self.visible.clone(),
            deleted: self.deleted.clone(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn largest_accepted_batch_projects_without_copying_the_batch_per_domain() {
        let mut batch = Operation {
            kind: "workspace-operation-v1".into(),
            id: "batch".into(),
            actor: "one".into(),
            counter: 1,
            intent: "edit".into(),
            changes: Vec::new(),
        };
        for n in 0..30_000 {
            batch.changes.push(Change {
                path: vec![
                    "session".into(),
                    format!("remote:worker/s{n}"),
                    "priority".into(),
                ],
                value: Some(value(&serde_json::json!(1))),
                legacy_time: None,
                legacy_writer: None,
            });
        }
        assert!(batch.valid());
        let later = Operation {
            kind: batch.kind.clone(),
            id: "later".into(),
            actor: "two".into(),
            counter: 2,
            intent: "edit".into(),
            changes: vec![Change {
                path: vec!["session".into(), "machine/s29999".into(), "priority".into()],
                value: Some(value(&serde_json::json!(3))),
                legacy_time: None,
                legacy_writer: None,
            }],
        };
        let input = [batch, later];
        let projection = project(
            &input,
            &BTreeMap::from([("worker".into(), "machine".into())]),
        );
        assert_eq!(projection.fields.len(), 30_000);
        for (id, expected) in [("machine/s0", 1), ("machine/s29999", 3)] {
            assert_eq!(
                decoded(
                    &projection.fields,
                    &["session".into(), id.into(), "priority".into()]
                ),
                Some(serde_json::json!(expected))
            );
        }
        // Canonicalization must never alter the journal's immutable original.
        assert_eq!(input[0].changes[0].path[1], "remote:worker/s0");
    }

    #[test]
    fn checkpoint_basis_prunes_archived_deleted_and_extra_inactive_sessions() {
        let ch = |path: &[&str], val: serde_json::Value| Change {
            path: path.iter().map(|s| (*s).into()).collect(),
            value: Some(value(&val)),
            legacy_time: None,
            legacy_writer: None,
        };
        let op = |id: &str, counter: i64, intent: &str, changes: Vec<Change>| Operation {
            kind: "workspace-operation-v1".into(),
            id: id.into(),
            actor: "mac".into(),
            counter,
            intent: intent.into(),
            changes,
        };
        let ops = vec![
            op("obs-active", 1, "observe", vec![ch(&["session", "mac/live", "workspace"], serde_json::json!("w1"))]),
            op("obs-archived", 2, "observe", vec![ch(&["session", "mac/arch", "workspace"], serde_json::json!("w1"))]),
            op("life-archived", 3, "lifecycle", vec![ch(&["session", "mac/arch", "archived"], serde_json::json!(true))]),
            op("obs-deleted", 4, "observe", vec![ch(&["session", "mac/del", "workspace"], serde_json::json!("w1"))]),
            op("life-deleted", 5, "lifecycle", vec![ch(&["session", "mac/del", "deleted"], serde_json::json!(true))]),
            op("obs-local-inactive", 6, "observe", vec![ch(&["session", "mac/local-arch", "workspace"], serde_json::json!("w1"))]),
            op("seed-dead", 7, "seed", vec![ch(&["session", "mac/arch", "order"], serde_json::json!(1))]),
            op("ws-del", 8, "edit", vec![ch(&["workspace", "w-old", "deleted"], serde_json::json!(true))]),
            op("clock-top", 9, "edit", vec![ch(&["workspace", "w1", "name"], serde_json::json!("Main"))]),
        ];
        let extra = BTreeSet::from(["mac/local-arch".to_string()]);
        let keep = checkpoint_basis_excluding(&ops, &extra);
        assert!(keep.contains("obs-active"));
        assert!(keep.contains("ws-del"), "workspace deletion tombstones stay");
        assert!(keep.contains("clock-top"));
        for dropped in ["obs-archived", "life-archived", "obs-deleted", "life-deleted", "obs-local-inactive", "seed-dead"] {
            assert!(!keep.contains(dropped), "expected {dropped} to be pruned from checkpoint basis");
        }
    }
}
