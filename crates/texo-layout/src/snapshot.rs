//! Materialize canonical registers into a device's read cache. Runtime state is not input.
use crate::operations::{Fields, decoded};
use anyhow::Result;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

#[derive(Clone, Deserialize)]
pub struct Identity {
    pub machine: String,
    #[serde(rename = "remoteMachines", default)]
    pub remotes: BTreeMap<String, String>,
    #[serde(default)]
    pub canonical_view: bool,
}
impl Identity {
    pub fn canonical(&self, id: &str) -> Option<String> {
        if self.canonical_view {
            return Some(id.into());
        }
        if id.is_empty()
            || (id.contains(':') && !id.starts_with("external:") && !id.contains("/external:"))
        {
            return None;
        }
        Some(if id.starts_with("external:") {
            format!("{}/{}", self.machine, id)
        } else if let Some((alias, raw)) = id.split_once('/') {
            let host = alias
                .strip_prefix('@')
                .map(str::to_string)
                .or_else(|| self.remotes.get(alias).cloned())
                .unwrap_or_else(|| format!("remote:{alias}"));
            format!("{host}/{raw}")
        } else {
            format!("{}/{id}", self.machine)
        })
    }
    pub fn local(&self, id: &str) -> Option<String> {
        if self.canonical_view {
            return Some(id.into());
        }
        let (host, raw) = id.split_once('/')?;
        Some(if host == self.machine {
            raw.into()
        } else if let Some(alias) = host.strip_prefix("remote:") {
            format!("{alias}/{raw}")
        } else {
            format!(
                "{}/{raw}",
                self.remotes
                    .iter()
                    .find(|(_, id)| *id == host)
                    .map(|(alias, _)| alias.clone())
                    .unwrap_or_else(|| format!("@{host}"))
            )
        })
    }
}

/// Account-wide structural rows. Native UI attaches available metadata and runtime state.
pub fn catalog(fields: &Fields) -> Result<Value> {
    let identity = Identity {
        machine: String::new(),
        remotes: BTreeMap::new(),
        canonical_view: true,
    };
    let state = materialize(
        fields,
        json!({"list":[],"currentID":""}),
        &identity,
        BTreeSet::new(),
    )?;
    let mut workspaces = Vec::new();
    for (index, w) in array(&state, "list").iter().enumerate() {
        let layout = &w["layout"];
        let folders = array(layout, "folders");
        let members = strings(&w["members"]);
        let merged = strings(&layout["mergedContainers"]);
        let temporary = strings(&layout["temporary"]);
        fn walk(
            parent: &str,
            depth: usize,
            layout: &Value,
            folders: &[Value],
            members: &BTreeSet<String>,
            merged: &BTreeSet<String>,
            temporary: &BTreeSet<String>,
            out: &mut Vec<Value>,
        ) {
            let is_merged = merged.contains(parent);
            let mut children: Vec<(String, String, i64, String)> = folders
                .iter()
                .filter(|f| f["parent"].as_str().unwrap_or_default() == parent)
                .map(|f| {
                    (
                        "folder".into(),
                        f["id"].as_str().unwrap().into(),
                        f["order"].as_i64().unwrap_or(0),
                        f["name"].as_str().unwrap_or_default().into(),
                    )
                })
                .collect();
            children.extend(
                members
                    .iter()
                    .filter(|id| layout["placement"][*id].as_str().unwrap_or_default() == parent)
                    .map(|id| {
                        (
                            "session".into(),
                            id.clone(),
                            layout["order"][id].as_i64().unwrap_or(if is_merged {
                                i64::MAX / 2
                            } else {
                                1_048_575
                            }),
                            String::new(),
                        )
                    }),
            );
            children.sort_by_key(|(kind, id, order, name)| {
                (
                    parent.is_empty() && temporary.contains(id),
                    order.saturating_add(if !is_merged && kind == "session" {
                        2_097_152
                    } else {
                        0
                    }),
                    if kind == "folder" { 0 } else { 2 },
                    name.clone(),
                    id.clone(),
                )
            });
            for (kind, id, _, name) in children {
                let at = out.len();
                out.push(json!({"kind":kind,"id":id,"name":name,"depth":depth,"count":0}));
                if kind == "folder" {
                    walk(
                        &id,
                        depth + 1,
                        layout,
                        folders,
                        members,
                        merged,
                        temporary,
                        out,
                    );
                    out[at]["count"] = json!(
                        out[at + 1..]
                            .iter()
                            .filter(|n| n["kind"] == "session")
                            .count()
                    );
                }
            }
        }
        let mut nodes = Vec::new();
        walk(
            "", 0, layout, &folders, &members, &merged, &temporary, &mut nodes,
        );
        workspaces.push(json!({"id":w["id"],"name":w["name"],"order":index,"nodes":nodes}));
    }
    Ok(json!(workspaces))
}

/// Import a native read cache into canonical account values. Window preferences stay local.
pub fn capture(state: Value, identity: &Identity, excluding: BTreeSet<String>) -> Fields {
    fn put(fields: &mut Fields, p: Vec<String>, v: Option<Value>) {
        if let Some(v) = v.filter(|v| !v.is_null()) {
            fields.insert(crate::operations::key(&p), crate::operations::value(&v));
        }
    }
    fn directory(fields: &mut Fields, kind: &str, id: &str, source: &Value, identity: &Identity) {
        let mut local = p(kind, id, "cwd");
        local.push(identity.machine.clone());
        put(fields, local, source.get("cwd").cloned());
        let mut remotes: Vec<_> = object(&source["remoteCwds"]).into_iter().collect();
        remotes.sort_by_key(|(id, _)| (id.len(), id.clone()));
        for (name, path) in remotes {
            let machine = if name.starts_with('@') {
                directory_machine(&name)
            } else {
                identity
                    .remotes
                    .get(&name)
                    .cloned()
                    .unwrap_or_else(|| format!("remote:{name}"))
            };
            if machine == identity.machine && source.get("cwd").is_some_and(|v| !v.is_null()) {
                continue;
            }
            let mut target = p(kind, id, "cwd");
            target.push(machine);
            let k = crate::operations::key(&target);
            if !fields.contains_key(&k) {
                put(fields, target, Some(path));
            }
        }
    }
    fn mark(fields: &mut Fields, kind: &str, canonical: &str, local: &str, layout: &Value) {
        if strings(&layout["suspended"]).contains(local) {
            put(fields, p(kind, canonical, "suspended"), Some(json!(true)));
        }
        for (property, name) in [
            ("priority", "priority"),
            ("tags", "tags"),
            ("status", "status"),
            ("notes", "note"),
        ] {
            let mut v = layout[property].get(local).cloned();
            if property == "tags" {
                if let Some(Value::Array(ref mut tags)) = v {
                    tags.sort_by(|a, b| a.as_str().cmp(&b.as_str()));
                }
            }
            put(fields, p(kind, canonical, name), v);
        }
    }
    let workspaces = array(&state, "list");
    let mut fields = Fields::new();
    for (index, w) in workspaces.iter().enumerate() {
        let Some(id) = w["id"].as_str() else { continue };
        let layout = &w["layout"];
        let empty_layout = layout.as_object().is_none_or(|m| {
            m.values().all(|v| {
                v.is_null()
                    || v.as_array().is_some_and(Vec::is_empty)
                    || v.as_object().is_some_and(serde_json::Map::is_empty)
            })
        });
        if workspaces.len() == 1
            && w["name"] == "默认"
            && strings(&w["members"]).is_empty()
            && empty_layout
            && w["cwd"].is_null()
            && w["webProfile"].is_null()
            && object(&w["remoteCwds"]).is_empty()
        {
            continue;
        }
        put(
            &mut fields,
            p("workspace", id, "name"),
            w.get("name").cloned(),
        );
        put(&mut fields, p("workspace", id, "order"), Some(json!(index)));
        put(
            &mut fields,
            p("workspace", id, "profile"),
            w.get("webProfile").cloned(),
        );
        for (tag, color) in object(&layout["tagColors"]) {
            let mut key = p("workspace", id, "tagColor");
            key.push(tag);
            put(&mut fields, key, Some(color));
        }
        directory(&mut fields, "workspace", id, w, identity);
        if strings(&layout["mergedContainers"]).contains("") {
            put(&mut fields, p("workspace", id, "merged"), Some(json!(true)));
        }
        for f in array(layout, "folders") {
            let Some(folder) = f["id"].as_str() else {
                continue;
            };
            put(
                &mut fields,
                p("folder", folder, "workspace"),
                Some(json!(id)),
            );
            for (name, property) in [
                ("name", "name"),
                ("parent", "parent"),
                ("order", "order"),
                ("profile", "webProfile"),
            ] {
                put(
                    &mut fields,
                    p("folder", folder, name),
                    f.get(property).cloned(),
                );
            }
            directory(&mut fields, "folder", folder, &f, identity);
            if strings(&layout["mergedContainers"]).contains(folder) {
                put(
                    &mut fields,
                    p("folder", folder, "merged"),
                    Some(json!(true)),
                );
            }
            mark(&mut fields, "folder", folder, folder, layout);
        }
        let mut members = strings(&w["members"]);
        if layout.get("externalMembers").is_some() {
            members.extend(strings(&layout["externalMembers"]));
        } else {
            // Legacy import only. New native commands persist an explicit relation.
            members.extend(strings(&layout["rootExternals"]));
            for name in ["placement", "priority", "tags", "status", "notes"] {
                members.extend(
                    object(&layout[name])
                        .keys()
                        .filter(|id| id.starts_with("external:"))
                        .cloned(),
                );
            }
        }
        for member in members.into_iter().filter(|id| !excluding.contains(id)) {
            let Some(canonical) = identity.canonical(&member) else {
                continue;
            };
            put(
                &mut fields,
                p("session", &canonical, "workspace"),
                Some(json!(id)),
            );
            put(
                &mut fields,
                p("session", &canonical, "folder"),
                layout["placement"].get(&member).cloned(),
            );
            put(
                &mut fields,
                p("session", &canonical, "order"),
                layout["order"].get(&member).cloned(),
            );
            if layout["placement"].get(&member).is_none()
                && strings(&layout["temporary"]).contains(&member)
            {
                put(
                    &mut fields,
                    p("session", &canonical, "temporary"),
                    Some(json!(true)),
                );
            }
            if let Some((machine, raw)) = canonical.split_once('/') {
                if let Some(raw) = raw.strip_prefix("external:") {
                    if let Some((provider, id)) = raw.split_once(':') {
                        put(
                            &mut fields,
                            p("session", &canonical, "reference"),
                            Some(
                                json!({"kind":"external","machine":machine,"provider":provider,"id":id}),
                            ),
                        );
                        put(
                            &mut fields,
                            p("session", &canonical, "arranged"),
                            Some(json!(
                                layout["placement"].get(&member).is_some()
                                    || strings(&layout["rootExternals"]).contains(&member)
                            )),
                        );
                    }
                }
            }
            mark(&mut fields, "session", &canonical, &member, layout);
        }
    }
    fields
}
fn p(kind: &str, id: &str, property: &str) -> Vec<String> {
    vec![kind.into(), id.into(), property.into()]
}
fn string(fields: &Fields, path: &[String]) -> Option<String> {
    decoded(fields, path)?.as_str().map(str::to_string)
}
fn array(v: &Value, name: &str) -> Vec<Value> {
    v[name].as_array().cloned().unwrap_or_default()
}
fn strings(v: &Value) -> BTreeSet<String> {
    v.as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .map(str::to_string)
        .collect()
}
fn object(v: &Value) -> BTreeMap<String, Value> {
    v.as_object()
        .map(|m| m.iter().map(|(k, v)| (k.clone(), v.clone())).collect())
        .unwrap_or_default()
}
fn set_optional(v: &mut Value, key: &str, value: Option<Value>) {
    if let Some(value) = value {
        v[key] = value;
    } else if let Some(v) = v.as_object_mut() {
        v.remove(key);
    }
}
fn empty_layout() -> Value {
    json!({"folders":[],"priority":{},"placement":{},"order":{}})
}

/// The machine a directory binding belongs to, in the form identities use.
///
/// Older Macs wrote their bindings under the raw machine id
/// (`00000000-0001-4000-8000-000000000001`); every current writer uses the relay name
/// derived from it (`mac-000000000001`, the same rule as Swift
/// `MachineIdentity.relayName(id:)`). Those legacy fields still arrive through migration
/// seeds, and compared raw they named a machine nobody has: the owning Mac lost its own
/// cwd to a "remote" called by a UUID, and other devices showed the UUID instead of the
/// machine's name. Converting here lets both forms resolve to the same machine.
fn directory_machine(raw: &str) -> String {
    let machine = raw.trim_start_matches('@');
    if is_machine_uuid(machine) {
        let short: String = machine
            .chars()
            .filter(char::is_ascii_alphanumeric)
            .take(12)
            .collect();
        format!("mac-{short}")
    } else {
        machine.to_string()
    }
}

fn is_machine_uuid(value: &str) -> bool {
    let parts: Vec<&str> = value.split('-').collect();
    parts.len() == 5
        && parts
            .iter()
            .zip([8, 4, 4, 4, 12])
            .all(|(part, len)| part.len() == len && part.chars().all(|c| c.is_ascii_hexdigit()))
}

fn directories(fields: &Fields, kind: &str, id: &str, target: &mut Value, identity: &Identity) {
    let mut remotes = serde_json::Map::new();
    let mut local = None;
    // Canonical fields may contain old @-prefixed machine keys. Prefer fewer markers.
    let mut bindings = Vec::new();
    for key in fields.keys() {
        if let Ok(path) = serde_json::from_str::<Vec<String>>(key) {
            if path.len() == 4 && path[0] == kind && path[1] == id && path[2] == "cwd" {
                if let Some(value) = decoded(fields, &path).filter(Value::is_string) {
                    let raw = path[3].trim_start_matches('@');
                    bindings.push((
                        path[3].chars().take_while(|c| *c == '@').count(),
                        is_machine_uuid(raw),
                        path[3].clone(),
                        value,
                    ));
                }
            }
        }
    }
    // Current keys before legacy raw-id keys of the same machine, then fewer markers.
    bindings.sort_by(|a, b| (&a.1, &a.0, &a.2).cmp(&(&b.1, &b.0, &b.2)));
    for (_, _, raw, value) in bindings {
        let machine = directory_machine(&raw);
        let machine = machine.as_str();
        if machine == identity.machine {
            if local.is_none() {
                local = Some(value);
            }
        } else {
            let alias = machine
                .strip_prefix("remote:")
                .map(str::to_string)
                .or_else(|| {
                    identity
                        .remotes
                        .iter()
                        .find(|(_, id)| *id == machine)
                        .map(|(alias, _)| alias.clone())
                })
                .unwrap_or_else(|| format!("@{machine}"));
            remotes.entry(alias).or_insert(value);
        }
    }
    set_optional(target, "cwd", local);
    set_optional(
        target,
        "remoteCwds",
        (!remotes.is_empty()).then(|| Value::Object(remotes)),
    );
}

fn marks(fields: &Fields, kind: &str, canonical: &str, local: &str, layout: &mut Value) {
    if decoded(fields, &p(kind, canonical, "suspended")) == Some(json!(true)) {
        let mut ids = strings(&layout["suspended"]);
        ids.insert(local.into());
        layout["suspended"] = json!(ids);
    }
    for (field, property) in [
        ("priority", "priority"),
        ("tags", "tags"),
        ("status", "status"),
        ("note", "notes"),
    ] {
        if let Some(v) = decoded(fields, &p(kind, canonical, field)) {
            let valid = match field {
                "priority" => v.as_i64().is_some_and(|n| (0..=3).contains(&n)),
                "tags" => v.as_array().is_some_and(|a| a.iter().all(Value::is_string)),
                "status" => v.is_string(),
                "note" => {
                    v["text"].is_string()
                        && (v.get("at").is_none() || v["at"].is_null() || v["at"].is_number())
                }
                _ => false,
            };
            if !valid {
                continue;
            }
            if !layout[property].is_object() {
                layout[property] = json!({});
            }
            layout[property][local] = v;
        }
    }
}

pub fn materialize(
    fields: &Fields,
    current: Value,
    identity: &Identity,
    preserving: BTreeSet<String>,
) -> Result<Value> {
    let private = |id: &str| preserving.contains(id) || identity.canonical(id).is_none();
    // A legacy address may establish a placeholder identity, but only a canonical
    // address can supply its value. Never promote noncanonical data into a new field.
    let entries: Vec<Vec<String>> = fields
        .keys()
        .filter_map(|key| serde_json::from_str(key).ok())
        .collect();
    let mut ids: Vec<String> = entries
        .iter()
        .filter(|p| p.len() == 3 && p[0] == "workspace" && p[2] == "name")
        .map(|p| p[1].clone())
        .collect::<BTreeSet<_>>()
        .into_iter()
        .collect();
    if ids.is_empty() {
        ids.push("texo-shared-default".into());
    }
    ids.sort_by_key(|id| {
        (
            decoded(fields, &p("workspace", id, "order"))
                .and_then(|v| v.as_i64())
                .unwrap_or(i64::MAX),
            id.clone(),
        )
    });
    let old = array(&current, "list");
    let mut list = Vec::new();
    for id in &ids {
        let prior = old.iter().find(|w| w["id"].as_str() == Some(id));
        let mut workspace = prior.cloned().unwrap_or_else(|| json!({"id":id}));
        let mut layout = prior
            .map(|w| w["layout"].clone())
            .filter(Value::is_object)
            .unwrap_or_else(empty_layout);
        layout["folders"] = json!([]);
        for name in ["placement", "order", "priority", "tags", "status", "notes"] {
            let table: serde_json::Map<String, Value> = object(&layout[name])
                .into_iter()
                .filter(|(id, _)| private(id))
                .collect();
            set_optional(
                &mut layout,
                name,
                if ["placement", "order", "priority"].contains(&name) || !table.is_empty() {
                    Some(Value::Object(table))
                } else {
                    None
                },
            );
        }
        for field in ["suspended", "rootExternals", "externalMembers"] {
            let ids: Vec<_> = strings(&layout[field])
                .into_iter()
                .filter(|id| private(id))
                .collect();
            set_optional(&mut layout, field, (!ids.is_empty()).then(|| json!(ids)));
        }
        let temporary: Vec<_> = strings(&layout["temporary"])
            .into_iter()
            .filter(|id| private(id))
            .collect();
        set_optional(
            &mut layout,
            "temporary",
            (!temporary.is_empty()).then(|| json!(temporary)),
        );
        let colors: serde_json::Map<_, _> = entries
            .iter()
            .filter(|p| p.len() == 4 && p[0] == "workspace" && p[1] == *id && p[2] == "tagColor")
            .filter_map(|p| {
                decoded(fields, p)
                    .filter(Value::is_string)
                    .map(|v| (p[3].clone(), v))
            })
            .collect();
        set_optional(
            &mut layout,
            "tagColors",
            (!colors.is_empty()).then(|| Value::Object(colors)),
        );
        set_optional(
            &mut layout,
            "mergedContainers",
            (decoded(fields, &p("workspace", id, "merged")) == Some(json!(true)))
                .then(|| json!([""])),
        );
        workspace["name"] =
            json!(string(fields, &p("workspace", id, "name")).unwrap_or_else(|| "默认".into()));
        workspace["members"] = json!(
            prior
                .map(|w| strings(&w["members"])
                    .into_iter()
                    .filter(|id| private(id))
                    .collect::<Vec<_>>())
                .unwrap_or_default()
        );
        set_optional(
            &mut workspace,
            "webProfile",
            decoded(fields, &p("workspace", id, "profile")).filter(Value::is_string),
        );
        directories(fields, "workspace", id, &mut workspace, identity);
        workspace["layout"] = layout;
        list.push(workspace);
    }
    for entry in entries
        .iter()
        .filter(|p| p.len() == 3 && p[2] == "workspace")
    {
        let Some(owner) = string(fields, entry) else {
            continue;
        };
        let at = ids.iter().position(|id| *id == owner).unwrap_or(0);
        if entry[0] == "folder" {
            if !ids.contains(&owner) {
                continue;
            }
            let id = &entry[1];
            let prior = old
                .iter()
                .flat_map(|w| array(&w["layout"], "folders"))
                .find(|f| f["id"].as_str() == Some(id));
            let mut folder = prior.unwrap_or_else(|| json!({"id":id,"collapsed":false}));
            folder["name"] = json!(string(fields, &p("folder", id, "name")).unwrap_or_default());
            folder["order"] = json!(
                decoded(fields, &p("folder", id, "order"))
                    .and_then(|v| v.as_i64())
                    .unwrap_or(0)
            );
            set_optional(
                &mut folder,
                "parent",
                decoded(fields, &p("folder", id, "parent")).filter(Value::is_string),
            );
            set_optional(
                &mut folder,
                "webProfile",
                decoded(fields, &p("folder", id, "profile")).filter(Value::is_string),
            );
            directories(fields, "folder", id, &mut folder, identity);
            list[at]["layout"]["folders"]
                .as_array_mut()
                .unwrap()
                .push(folder);
            if decoded(fields, &p("folder", id, "merged")) == Some(json!(true)) {
                let mut merged = strings(&list[at]["layout"]["mergedContainers"]);
                merged.insert(id.clone());
                list[at]["layout"]["mergedContainers"] = json!(merged);
            }
            marks(fields, "folder", id, id, &mut list[at]["layout"]);
        } else if entry[0] == "session" {
            let Some(local) = identity.local(&entry[1]) else {
                continue;
            };
            if preserving.contains(&local) {
                continue;
            }
            let mut members = strings(&list[at]["members"]);
            members.insert(local.clone());
            list[at]["members"] = json!(members);
            let layout = &mut list[at]["layout"];
            if let Some(folder) =
                decoded(fields, &p("session", &entry[1], "folder")).filter(Value::is_string)
            {
                layout["placement"][&local] = folder;
            }
            if let Some(order) =
                decoded(fields, &p("session", &entry[1], "order")).and_then(|v| v.as_i64())
            {
                layout["order"][&local] = json!(order);
            }
            if layout["placement"].get(&local).is_none()
                && decoded(fields, &p("session", &entry[1], "temporary")) == Some(json!(true))
            {
                let mut temporary = strings(&layout["temporary"]);
                temporary.insert(local.clone());
                layout["temporary"] = json!(temporary);
            }
            if decoded(fields, &p("session", &entry[1], "reference"))
                .is_some_and(|v| v["kind"] == "external")
                && decoded(fields, &p("session", &entry[1], "arranged")) == Some(json!(true))
                && layout["placement"].get(&local).is_none()
            {
                let mut roots = strings(&layout["rootExternals"]);
                roots.insert(local.clone());
                layout["rootExternals"] = json!(roots);
            }
            if decoded(fields, &p("session", &entry[1], "reference"))
                .is_some_and(|v| v["kind"] == "external")
            {
                let mut refs = strings(&layout["externalMembers"]);
                refs.insert(local.clone());
                layout["externalMembers"] = json!(refs);
            }
            marks(fields, "session", &entry[1], &local, layout);
        }
    }
    for workspace in &mut list {
        let members = strings(&workspace["members"]);
        let layout = &mut workspace["layout"];
        let mut folders = array(layout, "folders");
        let folder_ids: BTreeSet<_> = folders
            .iter()
            .filter_map(|f| f["id"].as_str().map(str::to_string))
            .collect();
        for folder in &mut folders {
            if folder["parent"]
                .as_str()
                .is_some_and(|p| !folder_ids.contains(p))
            {
                set_optional(folder, "parent", None);
            }
        }
        // Stable folder order makes cycle repair independent of arrival order.
        for at in 0..folders.len() {
            let mut seen =
                BTreeSet::from([folders[at]["id"].as_str().unwrap_or_default().to_string()]);
            let mut cursor = folders[at]["parent"].as_str().map(str::to_string);
            while let Some(parent) = cursor {
                if !seen.insert(parent.clone()) {
                    set_optional(&mut folders[at], "parent", None);
                    break;
                }
                cursor = folders
                    .iter()
                    .find(|f| f["id"].as_str() == Some(&parent))
                    .and_then(|f| f["parent"].as_str().map(str::to_string));
            }
        }
        let placement = object(&layout["placement"])
            .into_iter()
            .filter(|(_, v)| v.as_str().is_some_and(|id| folder_ids.contains(id)))
            .collect::<serde_json::Map<_, _>>();
        layout["placement"] = Value::Object(placement);
        let containers: BTreeSet<_> = folders
            .iter()
            .map(|f| f["parent"].as_str().unwrap_or_default().to_string())
            .chain(members.iter().map(|id| {
                layout["placement"][id]
                    .as_str()
                    .unwrap_or_default()
                    .to_string()
            }))
            .collect();
        for container in containers {
            let mut nodes: Vec<(String, String, i64)> = folders
                .iter()
                .filter(|f| f["parent"].as_str().unwrap_or_default() == container)
                .map(|f| {
                    (
                        "folder".into(),
                        f["id"].as_str().unwrap().into(),
                        f["order"].as_i64().unwrap_or(0),
                    )
                })
                .collect();
            nodes.extend(
                members
                    .iter()
                    .filter(|id| layout["placement"][*id].as_str().unwrap_or_default() == container)
                    .map(|id| {
                        (
                            "session".into(),
                            id.clone(),
                            layout["order"][id].as_i64().unwrap_or(1_048_575),
                        )
                    }),
            );
            let position = |node: &(String, String, i64)| {
                let id = if node.0 == "session" {
                    identity
                        .canonical(&node.1)
                        .unwrap_or_else(|| node.1.clone())
                } else {
                    node.1.clone()
                };
                string(fields, &p(&node.0, &id, "position"))
            };
            if !nodes.iter().any(|n| position(n).is_some()) {
                continue;
            }
            nodes.sort_by_key(|n| {
                (
                    position(n).unwrap_or_else(|| format!("z{:016x}", n.2.max(0))),
                    n.1.clone(),
                )
            });
            for (rank, node) in nodes.into_iter().enumerate() {
                if node.0 == "folder" {
                    if let Some(f) = folders
                        .iter_mut()
                        .find(|f| f["id"].as_str() == Some(&node.1))
                    {
                        f["order"] = json!(rank);
                    }
                } else {
                    layout["order"][&node.1] = json!(rank);
                }
            }
            let mut merged = strings(&layout["mergedContainers"]);
            merged.insert(container);
            layout["mergedContainers"] = json!(merged);
        }
        folders.sort_by_key(|f| {
            (
                f["order"].as_i64().unwrap_or(0),
                f["id"].as_str().unwrap_or_default().to_string(),
            )
        });
        layout["folders"] = json!(folders);
    }
    // Device-only external references survive deletion of their old shared workspace.
    for w in old.iter().filter(|w| {
        w["id"]
            .as_str()
            .is_some_and(|id| !ids.iter().any(|v| v == id))
    }) {
        for id in strings(&w["members"]).into_iter().filter(|id| private(id)) {
            let mut members = strings(&list[0]["members"]);
            members.insert(id.clone());
            list[0]["members"] = json!(members);
            for field in ["order", "priority", "tags", "status", "notes"] {
                if let Some(v) = w["layout"][field].get(&id) {
                    if !list[0]["layout"][field].is_object() {
                        list[0]["layout"][field] = json!({});
                    }
                    list[0]["layout"][field][&id] = v.clone();
                }
            }
            if let Some(tags) = w["layout"]["tags"][&id].as_array() {
                for tag in tags.iter().filter_map(Value::as_str) {
                    if list[0]["layout"]["tagColors"].get(tag).is_none() {
                        if let Some(color) = w["layout"]["tagColors"].get(tag) {
                            if !list[0]["layout"]["tagColors"].is_object() {
                                list[0]["layout"]["tagColors"] = json!({});
                            }
                            list[0]["layout"]["tagColors"][tag] = color.clone();
                        }
                    }
                }
            }
            if strings(&w["layout"]["temporary"]).contains(&id) {
                let mut ids = strings(&list[0]["layout"]["temporary"]);
                ids.insert(id);
                list[0]["layout"]["temporary"] = json!(ids);
            }
        }
        let mut external = strings(&list[0]["layout"]["rootExternals"]);
        external.extend(strings(&w["layout"]["rootExternals"]));
        if !external.is_empty() {
            list[0]["layout"]["rootExternals"] = json!(external);
        }
    }
    let current_id = current["currentID"]
        .as_str()
        .filter(|id| ids.iter().any(|v| v == id))
        .unwrap_or(&ids[0]);
    let current_id = current_id.to_string();
    let mut result = current;
    result["list"] = json!(list);
    result["currentID"] = json!(current_id);
    Ok(result)
}

#[cfg(test)]
mod directory_machine_tests {
    use super::*;

    const RAW: &str = "00000000-0001-4000-8000-000000000001";
    const RELAY: &str = "mac-000000000001";

    fn fields(bindings: &[(&str, &str)]) -> Fields {
        bindings
            .iter()
            .map(|(machine, path)| {
                let key = vec!["folder".to_string(), "f".into(), "cwd".into(), (*machine).into()];
                (crate::operations::key(&key), crate::operations::value(&json!(path)))
            })
            .collect()
    }

    fn view(bindings: &[(&str, &str)], machine: &str, remotes: &[(&str, &str)]) -> Value {
        let identity = Identity {
            machine: machine.into(),
            remotes: remotes.iter().map(|(a, m)| ((*a).into(), (*m).into())).collect(),
            canonical_view: false,
        };
        let mut folder = json!({"id": "f"});
        directories(&fields(bindings), "folder", "f", &mut folder, &identity);
        folder
    }

    #[test]
    fn raw_machine_id_uses_the_relay_name_rule() {
        assert_eq!(directory_machine(RAW), RELAY);
        assert_eq!(directory_machine(&format!("@{RAW}")), RELAY);
        assert_eq!(directory_machine("core-0000000001"), "core-0000000001");
        assert_eq!(directory_machine("@core"), "core");
        assert_eq!(directory_machine("remote:00000001"), "remote:00000001");
    }

    #[test]
    fn own_legacy_binding_is_the_local_cwd() {
        let folder = view(&[(RAW, "/Users/demo/projects/demo/workstation")], RELAY, &[]);
        assert_eq!(folder["cwd"], json!("/Users/demo/projects/demo/workstation"));
        assert!(folder.get("remoteCwds").is_none());
    }

    #[test]
    fn current_key_wins_over_the_legacy_key_of_the_same_machine() {
        let folder = view(&[(RAW, "/old"), (RELAY, "/new")], RELAY, &[]);
        assert_eq!(folder["cwd"], json!("/new"));
        assert!(folder.get("remoteCwds").is_none());
    }

    #[test]
    fn other_machine_legacy_binding_finds_its_alias_once() {
        let folder = view(
            &[(RAW, "/Users/demo/w"), (RELAY, "/Users/demo/w"), ("mac-000000000002", "/Users/n/w")],
            "mac-000000000002",
            &[("demo-agent", RELAY)],
        );
        assert_eq!(folder["cwd"], json!("/Users/n/w"));
        assert_eq!(folder["remoteCwds"], json!({"demo-agent": "/Users/demo/w"}));
    }

    #[test]
    fn unknown_machine_keeps_a_short_placeholder() {
        let folder = view(&[(RAW, "/w")], "mac-000000000002", &[]);
        assert_eq!(folder["remoteCwds"], json!({ format!("@{RELAY}"): "/w" }));
    }
}
