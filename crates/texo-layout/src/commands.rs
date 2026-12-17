//! Explicit account commands. Execution and connectivity do not decide ownership.
use crate::operations::{Change, Fields, Operation, between, decoded, value};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};

type Node = Vec<String>;
fn path(node: &[String], property: &str) -> Node {
    [node, &[property.into()]].concat()
}
pub(crate) fn random_id() -> String {
    use rand::Rng;
    let bytes: [u8; 16] = rand::rng().random();
    let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &hex[..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..]
    )
}

struct Builder<'a> {
    fields: BTreeMap<Node, Value>,
    changes: BTreeMap<Node, Change>,
    actor: &'a str,
    counter: i64,
    owner: &'a str,
    aliases: &'a BTreeMap<String, String>,
}
impl Builder<'_> {
    fn string(&self, p: &[String]) -> Option<String> {
        self.fields.get(p)?.as_str().map(str::to_string)
    }
    fn set(&mut self, p: Node, v: Option<Value>) {
        self.changes.insert(
            p.clone(),
            Change {
                path: p,
                value: v.filter(|v| !v.is_null()).map(|v| value(&v)),
                legacy_time: None,
                legacy_writer: None,
            },
        );
    }
    fn node(&self, raw: &str) -> Node {
        if self
            .fields
            .contains_key(&vec!["folder".into(), raw.into(), "workspace".into()])
        {
            return vec!["folder".into(), raw.into()];
        }
        let id = if let Some(id) = raw.strip_prefix("saved:") {
            id.to_string()
        } else if self
            .fields
            .contains_key(&vec!["session".into(), raw.into(), "workspace".into()])
        {
            raw.to_string()
        } else if let Some((prefix, id)) = raw.split_once('/') {
            let host = if prefix == "local" {
                self.owner.to_string()
            } else if let Some(host) = prefix.strip_prefix('@') {
                host.to_string()
            } else {
                self.aliases
                    .get(prefix)
                    .cloned()
                    .unwrap_or_else(|| format!("remote:{prefix}"))
            };
            format!("{host}/{id}")
        } else {
            format!("{}/{raw}", self.owner)
        };
        vec!["session".into(), id]
    }
    fn place(
        &mut self,
        node: &Node,
        workspace: &str,
        parent: Option<&str>,
        after: Option<Node>,
        temporary: bool,
        append: bool,
        preserve: bool,
    ) -> Result<()> {
        let mut positions = self.fields.clone();
        for change in self.changes.values() {
            if let Some(v) = &change.value {
                let mut fields = Fields::new();
                fields.insert(crate::operations::key(&change.path), v.clone());
                if let Some(v) = decoded(&fields, &change.path) {
                    positions.insert(change.path.clone(), v);
                }
            } else {
                positions.remove(&change.path);
            }
        }
        let parent_field = |id: &[String]| {
            if id[0] == "folder" {
                "parent"
            } else {
                "folder"
            }
        };
        let mut siblings: Vec<_> = positions
            .keys()
            .filter(|p| {
                p.len() == 3
                    && p[2] == "workspace"
                    && ["session", "folder"].contains(&p[0].as_str())
            })
            .map(|p| p[..2].to_vec())
            .filter(|id| {
                id != node
                    && positions.get(&path(id, "workspace")) == Some(&json!(workspace))
                    && positions
                        .get(&path(id, parent_field(id)))
                        .and_then(Value::as_str)
                        == parent
            })
            .collect();
        siblings.sort_by_key(|id| {
            (
                positions
                    .get(&path(id, "position"))
                    .and_then(Value::as_str)
                    .unwrap_or("z")
                    .to_string(),
                id.join("/"),
            )
        });
        let at = after
            .map(|id| siblings.iter().position(|p| *p == id).map_or(0, |p| p + 1))
            .unwrap_or(if append { siblings.len() } else { 0 });
        let left = at
            .checked_sub(1)
            .and_then(|at| positions.get(&path(&siblings[at], "position")))
            .and_then(Value::as_str);
        let right = siblings
            .get(at)
            .and_then(|id| positions.get(&path(id, "position")))
            .and_then(Value::as_str);
        let old = preserve
            .then(|| self.string(&path(node, "position")))
            .flatten();
        let position = if let Some(old) = old {
            old
        } else {
            let hash: String = Sha256::digest(
                format!("{}:{}:{}", self.actor, self.counter, node.join("/")).as_bytes(),
            )
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
            format!("{}V{}", between(left, right)?, &hash[..20])
        };
        self.set(path(node, "workspace"), Some(json!(workspace)));
        self.set(path(node, parent_field(node)), parent.map(|p| json!(p)));
        self.set(path(node, "position"), Some(json!(position)));
        self.set(path(node, "order"), None);
        if node[0] == "session" {
            self.set(
                path(node, "temporary"),
                Some(json!(temporary && parent.is_none())),
            );
        }
        Ok(())
    }
}

pub fn build(
    mut request: Value,
    fields: Fields,
    actor: &str,
    counter: i64,
    owner: &str,
    aliases: &BTreeMap<String, String>,
) -> Result<Operation> {
    ensure!((0..i64::MAX).contains(&counter), "布局版本超出范围");
    if let Some(name) = request["name"].as_str().map(|n| n.trim().to_string()) {
        ensure!(!name.is_empty(), "名称不能为空");
        request["name"] = json!(name);
    }
    if request["op"] == "set_tags" || request["op"] == "place_session" {
        if let Some(tags) = request["tags"].as_array() {
            request["tags"] = json!(crate::layout::normalized_tags(
                tags.iter()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect()
            ));
        }
    }
    if request["op"] == "set_priority" {
        ensure!(
            request["value"].is_null()
                || request["value"]
                    .as_i64()
                    .is_some_and(|n| (0..=3).contains(&n)),
            "优先级无效"
        );
        if request["value"] == 0 {
            request["value"] = Value::Null;
        }
    }
    if request["op"] == "set_note" && request.get("text").is_some() {
        request["note"]=request["text"].as_str().map(|s|s.trim()).filter(|s|!s.is_empty()).map(|s|json!({"text":s,"at":request["at"].as_f64().unwrap_or_else(||std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_secs_f64())})).unwrap_or(Value::Null);
    }

    if request["op"] == "set_tag_color" {
        let tag = request["tag"]
            .as_str()
            .context("缺少标签")?
            .trim()
            .to_string();
        ensure!(!tag.is_empty(), "标签不能为空");
        request["tag"] = json!(tag);
        ensure!(
            request["color"].is_null()
                || request["color"].as_str().is_some_and(|c| [
                    "red", "orange", "yellow", "green", "teal", "blue", "purple", "pink"
                ]
                .contains(&c)),
            "标签颜色无效"
        );
    }
    for field in ["cwd"] {
        if let Some(raw) = request[field].as_str() {
            let value = raw.trim().to_string();
            request[field] = if value.is_empty() {
                Value::Null
            } else {
                json!(value)
            };
        }
    }
    let mut decoded_fields = BTreeMap::new();
    for k in fields.keys() {
        let p: Node = serde_json::from_str(k)?;
        if let Some(v) = decoded(&fields, &p) {
            decoded_fields.insert(p, v);
        }
    }
    let mut b = Builder {
        fields: decoded_fields,
        changes: BTreeMap::new(),
        actor,
        counter,
        owner,
        aliases,
    };
    let str = |name: &str| request[name].as_str();
    let node = str("canonical")
        .map(|id| vec!["session".into(), id.into()])
        .or_else(|| str("session").map(|s| b.node(s)))
        .or_else(|| str("node").map(|s| b.node(s)))
        .or_else(|| str("folder").map(|f| vec!["folder".into(), f.into()]));
    let workspace = str("workspace")
        .or_else(|| str("expected_workspace"))
        .map(str::to_string)
        .or_else(|| node.as_ref().and_then(|n| b.string(&path(n, "workspace"))))
        .unwrap_or_default();
    let subject = || node.clone().context("Tab 不存在");
    let op = str("op").context("缺少布局操作")?;
    match op {
        "create_workspace" => {
            let name = str("name")
                .filter(|n| !n.trim().is_empty())
                .context("工作区名称不能为空")?;
            let n = vec![
                "workspace".into(),
                str("id").map(str::to_string).unwrap_or_else(random_id),
            ];
            let order = b
                .fields
                .iter()
                .filter(|(p, _)| p.len() == 3 && p[0] == "workspace" && p[2] == "order")
                .filter_map(|(_, v)| v.as_i64())
                .max()
                .map_or(Ok(0), |v| v.checked_add(1).context("排序超出范围"))?;
            b.set(path(&n, "name"), Some(json!(name)));
            b.set(path(&n, "order"), Some(json!(order)));
        }
        "rename_workspace" => {
            ensure!(
                b.fields
                    .contains_key(&vec!["workspace".into(), workspace.clone(), "name".into()]),
                "工作区不存在"
            );
            b.set(
                vec!["workspace".into(), workspace.clone(), "name".into()],
                request.get("name").cloned(),
            );
        }
        "delete_workspace" => {
            let mut spaces: Vec<_> = b
                .fields
                .keys()
                .filter(|p| p.len() == 3 && p[0] == "workspace" && p[2] == "name")
                .map(|p| p[1].clone())
                .collect();
            spaces.sort_by_key(|id| {
                (
                    b.fields
                        .get(&vec!["workspace".into(), id.clone(), "order".into()])
                        .and_then(Value::as_i64)
                        .unwrap_or(i64::MAX),
                    id.clone(),
                )
            });
            ensure!(spaces.len() > 1, "最后一个工作区不能删除");
            let at = spaces
                .iter()
                .position(|w| *w == workspace)
                .context("工作区不存在")?;
            spaces.remove(at);
            let next = &spaces[at.min(spaces.len() - 1)];
            let nodes: Vec<_> = b
                .fields
                .iter()
                .filter(|(p, v)| p.len() == 3 && p[2] == "workspace" && **v == json!(workspace))
                .map(|(p, _)| p[..2].to_vec())
                .collect();
            for n in nodes {
                if n[0] == "folder" {
                    b.set(path(&n, "deleted"), Some(json!(true)));
                } else {
                    let temporary = b.fields.get(&path(&n, "temporary")) == Some(&json!(true));
                    b.place(&n, next, None, None, temporary, true, false)?;
                    for p in ["tags", "status", "note"] {
                        b.set(path(&n, p), None);
                    }
                }
            }
            b.set(
                vec!["workspace".into(), workspace.clone(), "deleted".into()],
                Some(json!(true)),
            );
        }
        "create_folder" => {
            ensure!(
                b.fields
                    .contains_key(&vec!["workspace".into(), workspace.clone(), "name".into()]),
                "工作区不存在"
            );
            if let Some(parent) = str("parent") {
                ensure!(
                    b.fields
                        .get(&vec!["folder".into(), parent.into(), "workspace".into()])
                        == Some(&json!(workspace)),
                    "目标分组不存在"
                );
            }
            let n = vec![
                "folder".into(),
                str("id").map(str::to_string).unwrap_or_else(random_id),
            ];
            b.set(path(&n, "name"), request.get("name").cloned());
            if let Some(cwd) = request.get("cwd") {
                ensure!(cwd.is_null() || cwd.is_string(), "项目目录必须是路径");
                b.set([n.clone(), vec!["cwd".into(), owner.into()]].concat(), Some(cwd.clone()));
            }
            b.place(&n, &workspace, str("parent"), None, false, true, false)?;
        }
        "rename_folder" => b.set(path(&subject()?, "name"), request.get("name").cloned()),
        "delete_folder_tree" => {
            let n = subject()?;
            let mut doomed = BTreeSet::from([n[1].clone()]);
            loop {
                let prior = doomed.len();
                let children: Vec<_> = b
                    .fields
                    .iter()
                    .filter(|(p, v)| {
                        p.len() == 3
                            && p[0] == "folder"
                            && p[2] == "parent"
                            && v.as_str().is_some_and(|id| doomed.contains(id))
                    })
                    .map(|(p, _)| p[1].clone())
                    .collect();
                doomed.extend(children);
                if prior == doomed.len() {
                    break;
                }
            }
            let sessions: Vec<_> = b
                .fields
                .iter()
                .filter(|(p, v)| {
                    p.len() == 3
                        && p[0] == "session"
                        && p[2] == "folder"
                        && v.as_str().is_some_and(|id| doomed.contains(id))
                })
                .map(|(p, _)| p[..2].to_vec())
                .collect();
            for node in sessions {
                b.place(&node, &workspace, None, None, false, true, false)?;
            }
            for id in doomed {
                b.set(
                    vec!["folder".into(), id, "deleted".into()],
                    Some(json!(true)),
                );
            }
        }
        "delete_folder" => {
            let n = subject()?;
            let parent = b.string(&path(&n, "parent"));
            let children: Vec<_> = b
                .fields
                .iter()
                .filter(|(p, v)| {
                    p.len() == 3
                        && ["parent", "folder"].contains(&p[2].as_str())
                        && **v == json!(n[1])
                })
                .map(|(p, _)| p[..2].to_vec())
                .collect();
            for child in children {
                b.place(
                    &child,
                    &workspace,
                    parent.as_deref(),
                    None,
                    false,
                    true,
                    false,
                )?;
            }
            b.set(path(&n, "deleted"), Some(json!(true)));
        }
        "move_folder" | "move_to_folder" | "move_to_workspace" | "set_temporary" | "reorder"
        | "place_session" | "place_node" => {
            let n = subject()?;
            if op == "place_session" {
                if let Some(id) = request.get("creationID") {
                    if b.fields.get(&path(&n, "creationID")) == Some(id) {
                        b.set(path(&n, "creationID"), Some(id.clone()));
                        return Ok(Operation {
                            kind: "workspace-operation-v1".into(),
                            id: random_id(),
                            actor: actor.into(),
                            counter,
                            intent: "edit".into(),
                            changes: b.changes.into_values().collect(),
                        });
                    }
                    b.set(path(&n, "creationID"), Some(id.clone()));
                }
            }
            let dest = str("to").unwrap_or(&workspace);
            ensure!(
                b.fields
                    .contains_key(&vec!["workspace".into(), dest.into(), "name".into()]),
                "目标工作区不存在"
            );
            let old_parent = b.string(&path(
                &n,
                if n[0] == "folder" { "parent" } else { "folder" },
            ));
            let parent = match op {
                "move_to_workspace" | "set_temporary" => None,
                "move_folder" | "place_node" => str("parent"),
                "reorder" => old_parent.as_deref(),
                _ => str("folder"),
            };
            if let Some(parent) = parent {
                ensure!(
                    b.fields
                        .get(&vec!["folder".into(), parent.into(), "workspace".into()])
                        == Some(&json!(dest)),
                    "目标分组不存在"
                );
                let mut cursor = Some(parent.to_string());
                let mut seen = BTreeSet::new();
                while let Some(id) = cursor {
                    ensure!(
                        n != vec!["folder".to_string(), id.clone()],
                        "分组不能移入自身子树"
                    );
                    if !seen.insert(id.clone()) {
                        break;
                    }
                    cursor = b.string(&vec!["folder".into(), id, "parent".into()]);
                }
            }
            let temporary = request["temporary"].as_bool().unwrap_or_else(|| {
                if op == "reorder" {
                    b.fields.get(&path(&n, "temporary")) == Some(&json!(true))
                } else {
                    op == "place_session" && parent.is_none()
                }
            });
            let after = str("after").map(|s| b.node(s));
            b.place(
                &n,
                dest,
                parent,
                after,
                temporary,
                !["reorder", "place_session"].contains(&op),
                false,
            )?;
            if op == "place_session" {
                if let Some(tags) = request.get("tags") {
                    b.set(path(&n, "tags"), Some(tags.clone()));
                }
            }
        }
        "move_folder_to_workspace" => {
            let root = str("folder").context("缺少分组")?;
            let dest = str("to").context("缺少目标工作区")?;
            ensure!(
                b.fields
                    .contains_key(&vec!["workspace".into(), dest.into(), "name".into()]),
                "目标工作区不存在"
            );
            let mut descendants = BTreeSet::from([root.to_string()]);
            loop {
                let size = descendants.len();
                let children: Vec<_> = b
                    .fields
                    .iter()
                    .filter(|(p, v)| {
                        p.len() == 3
                            && p[0] == "folder"
                            && p[2] == "parent"
                            && v.as_str().is_some_and(|p| descendants.contains(p))
                    })
                    .map(|(p, _)| p[1].clone())
                    .collect();
                descendants.extend(children);
                if descendants.len() == size {
                    break;
                }
            }
            let nodes: Vec<_> = b
                .fields
                .keys()
                .filter(|p| {
                    p.len() == 3
                        && p[2] == "workspace"
                        && ((p[0] == "folder" && descendants.contains(&p[1]))
                            || (p[0] == "session"
                                && b.string(&path(&p[..2], "folder"))
                                    .is_some_and(|p| descendants.contains(&p))))
                })
                .map(|p| p[..2].to_vec())
                .collect();
            for n in nodes {
                let is_root = n == vec!["folder".to_string(), root.into()];
                let parent = if is_root {
                    None
                } else {
                    b.string(&path(
                        &n,
                        if n[0] == "folder" { "parent" } else { "folder" },
                    ))
                };
                b.place(&n, dest, parent.as_deref(), None, false, true, !is_root)?;
            }
        }
        "confirmed_archive" => b.set(
            path(&subject()?, "archived"),
            request.get("archived").cloned(),
        ),
        "confirmed_delete" => b.set(path(&subject()?, "deleted"), Some(json!(true))),
        "set_priority" | "set_status" | "set_tags" | "set_note" | "set_suspended" => {
            let property = op.strip_prefix("set_").unwrap();
            b.set(
                path(&subject()?, property),
                request
                    .get(if op == "set_priority" {
                        "value"
                    } else {
                        property
                    })
                    .cloned(),
            );
        }
        "set_tag_color" => b.set(
            vec![
                "workspace".into(),
                workspace.clone(),
                "tagColor".into(),
                str("tag").context("缺少标签")?.into(),
            ],
            request.get("color").cloned(),
        ),
        "set_workspace_cwd" | "set_folder_remote_cwd" => {
            let raw = str("machine").unwrap_or("local");
            let machine = if raw == "local" {
                owner.to_string()
            } else if raw.starts_with('@') {
                raw.trim_start_matches('@').to_string()
            } else {
                aliases
                    .get(raw)
                    .cloned()
                    .unwrap_or_else(|| format!("remote:{raw}"))
            };
            ensure!(!machine.is_empty(), "缺少机器身份");
            let n = if op == "set_workspace_cwd" {
                vec!["workspace".into(), workspace]
            } else {
                vec!["folder".into(), str("folder").context("缺少分组")?.into()]
            };
            b.set(
                [n, vec!["cwd".into(), machine]].concat(),
                request.get("cwd").cloned(),
            );
        }
        "set_folder_cwd" => b.set(
            vec![
                "folder".into(),
                str("folder").context("缺少分组")?.into(),
                "cwd".into(),
                owner.into(),
            ],
            request.get("cwd").cloned(),
        ),
        "set_folder_web_profile" => b.set(
            path(&subject()?, "profile"),
            request.get("profile").cloned(),
        ),
        "manage_folder" => {
            let folder = str("folder").context("缺少分组")?;
            ensure!(
                b.fields
                    .get(&vec!["folder".into(), folder.into(), "workspace".into()])
                    == Some(&json!(workspace)),
                "分组不存在"
            );
            let n = vec!["folder".into(), folder.to_string()];
            if let Some(p) = request.get("priority").filter(|v| !v.is_null()) {
                b.set(path(&n, "priority"), if p.as_i64() == Some(0) { None } else { Some(p.clone()) });
            }
            if let Some(s) = request.get("status").filter(|v| !v.is_null()) {
                b.set(path(&n, "status"), if s.as_str() == Some("") { None } else { Some(s.clone()) });
            }
            if let Some(tags) = request.get("tags").and_then(Value::as_array) {
                let normalized = crate::layout::normalized_tags(
                    tags.iter().filter_map(Value::as_str).map(str::to_string).collect(),
                );
                b.set(path(&n, "tags"), if normalized.is_empty() { None } else { Some(json!(normalized)) });
            }
        }
        "manage_session" => {
            let session = str("session").context("缺少会话")?;
            let n = b.node(session);
            let action = request.get("action").context("缺少动作")?;
            let kind = action.get("kind").and_then(Value::as_str).context("缺少动作类型")?;
            match kind {
                "set" => {
                    if let Some(p) = action.get("priority").filter(|v| !v.is_null()) {
                        b.set(path(&n, "priority"), if p.as_i64() == Some(0) { None } else { Some(p.clone()) });
                    }
                    if let Some(s) = action.get("status").filter(|v| !v.is_null()) {
                        b.set(path(&n, "status"), if s.as_str() == Some("") { None } else { Some(s.clone()) });
                    }
                    if let Some(tags) = action.get("tags").and_then(Value::as_array) {
                        let normalized = crate::layout::normalized_tags(
                            tags.iter().filter_map(Value::as_str).map(str::to_string).collect(),
                        );
                        b.set(path(&n, "tags"), if normalized.is_empty() { None } else { Some(json!(normalized)) });
                    }
                }
                "note" => {
                    let text = action.get("text").and_then(Value::as_str).map(str::trim).unwrap_or("");
                    b.set(path(&n, "note"), if text.is_empty() { None } else { Some(json!(text)) });
                }
                "suspended" => {
                    let suspended = action.get("suspended").and_then(Value::as_bool).unwrap_or(false);
                    b.set(path(&n, "suspended"), if suspended { Some(json!(true)) } else { None });
                }
                "temporary" => {
                    let temporary = action.get("temporary").and_then(Value::as_bool).unwrap_or(false);
                    b.place(&n, &workspace, None, None, temporary, true, false)?;
                }
                "move" => {
                    let dest = action.get("workspace").and_then(Value::as_str).context("缺少目标工作区")?;
                    let folder = action.get("folder").and_then(Value::as_str);
                    ensure!(
                        b.fields.contains_key(&vec!["workspace".into(), dest.into(), "name".into()]),
                        "目标工作区不存在"
                    );
                    if let Some(f) = folder {
                        ensure!(
                            b.fields.get(&vec!["folder".into(), f.into(), "workspace".into()]) == Some(&json!(dest)),
                            "目标分组不存在"
                        );
                    }
                    b.place(&n, dest, folder, None, false, true, false)?;
                }
                "place" => {
                    let parent = action.get("parent").and_then(Value::as_str);
                    let temporary = action.get("temporary").and_then(Value::as_bool).unwrap_or(false);
                    let after = action.get("after").and_then(Value::as_str).map(|s| b.node(s));
                    if let Some(f) = parent {
                        ensure!(
                            b.fields.get(&vec!["folder".into(), f.into(), "workspace".into()]) == Some(&json!(workspace)),
                            "目标分组不存在"
                        );
                    }
                    b.place(&n, &workspace, parent, after, temporary, true, false)?;
                }
                _ => bail!("不支持的会话动作：{kind}"),
            }
        }
        "set_workspace_web_profile" => b.set(
            vec!["workspace".into(), workspace, "profile".into()],
            request
                .get("profile")
                .filter(|v| v.as_str() != Some(""))
                .cloned(),
        ),
        other => bail!("不支持的布局操作：{other}"),
    }
    ensure!(!b.changes.is_empty(), "操作没有修改目标");
    let operation = Operation {
        kind: "workspace-operation-v1".into(),
        id: random_id(),
        actor: actor.into(),
        counter,
        intent: if op.starts_with("confirmed_") {
            "lifecycle"
        } else {
            "edit"
        }
        .into(),
        changes: b.changes.into_values().collect(),
    };
    ensure!(operation.valid(), "布局操作无效");
    Ok(operation)
}

#[cfg(test)]
mod directory_creation_tests {
    use super::*;
    use crate::operations::{decoded, key};
    #[test]
    fn creation_directory_uses_the_original_machine_owner_in_one_operation() {
        let aliases=BTreeMap::new();
        let workspace=build(json!({"op":"create_workspace","id":"w","name":"工作"}),Fields::new(),"actor",1,"my-mac",&aliases).unwrap();
        let fields=crate::operations::project(&[workspace.clone()],&aliases).fields;
        let group=build(json!({"op":"create_folder","workspace":"w","id":"f","name":"项目","parent":null,"cwd":"/tmp/new project"}),fields,"actor",2,"my-mac",&aliases).unwrap();
        let fields=crate::operations::project(&[workspace,group],&aliases).fields;
        assert_eq!(decoded(&fields,&["folder".into(),"f".into(),"cwd".into(),"my-mac".into()]),Some(json!("/tmp/new project")));
        assert!(!fields.contains_key(&key(&["folder".into(),"f".into(),"cwd".into(),"local".into()])));
    }
}
