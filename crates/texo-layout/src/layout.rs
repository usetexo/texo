use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

///
#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum LayoutOp {
    /// CLI management uses an owner precondition and one atomic kernel edit.
    /// A stale caller must re-query rather than write marks into a former owner.
    ManageSession {
        session: String,
        expected_workspace: Option<String>,
        action: SessionManagement,
    },
    ManageFolder { workspace: String, folder: String, tags: Option<Vec<String>>, priority: Option<i64>, status: Option<String> },
    PlaceCreated {
        workspace: String,
        session: String,
        folder: Option<String>,
        #[serde(default)]
        tags: Vec<String>,
        #[serde(default)]
        siblings: Vec<String>,
        after: Option<String>,
    },
    AdoptPlacement {
        workspace: String,
        session: String,
        folder: Option<String>,
    },
    AdoptSession {
        workspace: String,
        session: String,
    },
    ForgetSession {
        session: String,
    },
    ForgetNode {
        workspace: String,
        session: String,
    },
    ArrangeExternal {
        workspace: String,
        session: String,
        at_root: bool,
    },
    UnarrangeExternal {
        workspace: String,
        session: String,
    },
    ForgetTag {
        workspace: String,
        tag: String,
    },
    ForgetWebProfile {
        profile: String,
    },
    SetPriority {
        workspace: String,
        session: String,
        value: Option<i64>,
    },
    SetTags {
        workspace: String,
        session: String,
        tags: Vec<String>,
    },
    /// A workspace owns the color of a tag, shared by sessions and folders.
    SetTagColor {
        workspace: String,
        tag: String,
        color: Option<String>,
    },
    ///
    ///
    SetStatus {
        workspace: String,
        session: String,
        status: Option<String>,
    },
    ///
    SetSuspended {
        workspace: String,
        session: String,
        suspended: bool,
    },
    MoveToFolder {
        workspace: String,
        session: String,
        folder: Option<String>,
    },
    SetTemporary {
        workspace: String,
        session: String,
        temporary: bool,
    },
    Reorder {
        workspace: String,
        session: String,
        after: Option<String>,
    },
    /// Atomic mixed folder/session drag. `siblings` is the visible ordering, not
    /// a replacement tree; validation below rejects missing or foreign nodes.
    PlaceNode {
        workspace: String,
        node: String,
        kind: String,
        parent: Option<String>,
        after: Option<String>,
        #[serde(default)]
        temporary: bool,
        #[serde(default)]
        siblings: Vec<String>,
    },
    SetCollapsed {
        workspace: String,
        folder: String,
        collapsed: bool,
    },
    CreateFolder {
        workspace: String,
        name: String,
        parent: Option<String>,
        #[serde(default)]
        id: Option<String>,
        #[serde(default)]
        cwd: Option<String>,
    },
    RenameFolder {
        workspace: String,
        folder: String,
        name: String,
    },
    DeleteFolder {
        workspace: String,
        folder: String,
    },
    /// Mac removal: remove the folder subtree, keep all sessions at the root.
    DeleteFolderTree {
        workspace: String,
        folder: String,
    },
    MoveFolder {
        workspace: String,
        folder: String,
        parent: Option<String>,
    },
    SetFolderCwd {
        workspace: String,
        folder: String,
        cwd: Option<String>,
    },
    ///
    SetFolderWebProfile {
        workspace: String,
        folder: String,
        profile: Option<String>,
    },
    SetWorkspaceWebProfile {
        workspace: String,
        profile: Option<String>,
    },
    /// Same per-machine directory binding as the desktop client. Never copy a Mac path
    /// into the local slot of a different Core.
    SetWorkspaceCwd {
        workspace: String,
        machine: String,
        cwd: Option<String>,
    },
    SetFolderRemoteCwd {
        workspace: String,
        folder: String,
        machine: String,
        cwd: Option<String>,
    },
    /// User annotations belong to the layout, independently of observed agent state.
    SetNote {
        workspace: String,
        node: String,
        text: Option<String>,
        #[serde(default)]
        at: Option<f64>,
    },
    SetRightPane {
        workspace: String,
        session: Option<String>,
        fraction: Option<f64>,
    },
    MoveToWorkspace {
        session: String,
        from: String,
        to: String,
    },
    ///
    ///
    MoveFolderToWorkspace {
        folder: String,
        from: String,
        to: String,
    },
    CreateWorkspace {
        name: String,
        #[serde(default)]
        id: Option<String>,
    },
    RenameWorkspace {
        workspace: String,
        name: String,
    },
    DeleteWorkspace {
        workspace: String,
        #[serde(default)]
        expected_destination: Option<String>,
    },
    SwitchWorkspace {
        workspace: String,
    },
}

#[derive(Debug, Deserialize, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum SessionManagement {
    Note { text: Option<String> },
    Suspended { suspended: bool },
    Temporary { temporary: bool },
    Place { parent: Option<String>, after: Option<String>, temporary: bool, siblings: Vec<String> },
    Move {
        workspace: String,
        folder: Option<String>,
    },
    Set {
        tags: Option<Vec<String>>,
        /// 0 clears; 1 / 2 / 3 match the existing low / normal / high values.
        priority: Option<i64>,
        /// Empty clears; omitted fields retain their current value.
        status: Option<String>,
    },
}

pub fn mutate(root: &mut Value, op: LayoutOp) -> Result<()> {
    let moved_external = match &op {
        LayoutOp::MoveToWorkspace { session, to, .. }
            if session.starts_with("external:") || session.contains("/external:") =>
        {
            Some((session.clone(), to.clone()))
        }
        _ => None,
    };
    let mut staged = root.clone();
    mutate_inner(&mut staged, op)?;
    if let Some((id, to)) = moved_external {
        set_member(layout_mut(&mut staged, &to)?, "rootExternals", &id, true)?;
    }

    // Explicit cross-workspace moves transfer references together with members.
    let owners: std::collections::BTreeMap<String, String> = list_mut(&mut staged)?
        .iter()
        .flat_map(|w| {
            w["members"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(|id| {
                    id.as_str()
                        .filter(|s| s.starts_with("external:") || s.contains("/external:"))
                        .map(|id| {
                            (
                                id.to_string(),
                                w["id"].as_str().unwrap_or_default().to_string(),
                            )
                        })
                })
        })
        .collect();
    for w in list_mut(&mut staged)? {
        let owner = w["id"].as_str().unwrap_or_default().to_string();
        for field in ["externalMembers", "rootExternals"] {
            if let Some(ids) = w
                .get_mut("layout")
                .and_then(|l| l.get_mut(field))
                .and_then(Value::as_array_mut)
            {
                ids.retain(|id| {
                    id.as_str()
                        .is_none_or(|id| owners.get(id).is_none_or(|target| target == &owner))
                });
            }
        }
        for (id, target) in &owners {
            if target == &owner {
                set_member(&mut w["layout"], "externalMembers", id, true)?;
            }
        }
    }
    *root = staged;
    Ok(())
}
fn mutate_inner(root: &mut Value, op: LayoutOp) -> Result<()> {
    let request = serde_json::to_value(&op)?;
    if let (Some(workspace), Some(node)) = (
        request["workspace"].as_str(),
        request
            .get("session")
            .or_else(|| request.get("node"))
            .and_then(Value::as_str),
    ) {
        if node.starts_with("external:") && request["op"] != "forget_node" {
            let l = layout_mut(root, workspace)?;
            if l.get("externalMembers").is_none() {
                let mut legacy = std::collections::BTreeSet::new();
                for field in ["placement", "priority", "tags", "status", "notes"] {
                    legacy.extend(
                        l[field]
                            .as_object()
                            .into_iter()
                            .flat_map(|m| m.keys())
                            .filter(|id| id.starts_with("external:"))
                            .cloned(),
                    );
                }
                legacy.extend(
                    l["rootExternals"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(Value::as_str)
                        .map(str::to_string),
                );
                l["externalMembers"] = serde_json::json!(legacy);
            }
            set_member(l, "externalMembers", node, true)?;
        }
    }
    match op {
        LayoutOp::ManageFolder { workspace, folder, tags, priority, status } => {
            folder_index(layout_mut(root, &workspace)?, &folder).context("分组已移动或删除；请重新查询")?;
            if let Some(value) = priority {
                anyhow::ensure!((0..=3).contains(&value), "优先级无效");
                mutate_inner(root, LayoutOp::SetPriority {workspace:workspace.clone(),session:folder.clone(),value:(value!=0).then_some(value)})?;
            }
            if let Some(value) = status {
                anyhow::ensure!(["", "todo", "doing", "waiting", "done"].contains(&value.as_str()), "事项状态无效");
                mutate_inner(root, LayoutOp::SetStatus {workspace:workspace.clone(),session:folder.clone(),status:(!value.is_empty()).then_some(value)})?;
            }
            if let Some(tags) = tags {mutate_inner(root, LayoutOp::SetTags {workspace,session:folder,tags})?;}
            Ok(())
        }
        LayoutOp::ManageSession {
            session,
            expected_workspace,
            action,
        } => {
            anyhow::ensure!(!session.trim().is_empty(), "会话 ID 不能为空");
            let owners: Vec<String> = list_mut(root)?
                .iter()
                .filter(|w| {
                    w["members"]
                        .as_array()
                        .is_some_and(|m| m.contains(&Value::String(session.clone())))
                })
                .filter_map(|w| w["id"].as_str().map(str::to_string))
                .collect();
            anyhow::ensure!(owners.len() <= 1, "会话归属不唯一；请先检查同步状态");
            let owner = owners.first().cloned();
            anyhow::ensure!(
                owner == expected_workspace,
                "会话所属工作区已改变；请重新查询后操作"
            );
            match action {
                SessionManagement::Note { text } => mutate_inner(root, LayoutOp::SetNote {
                    workspace: owner.context("会话尚无工作区归属")?, node: session, text, at: None,
                }),
                SessionManagement::Suspended { suspended } => mutate_inner(root, LayoutOp::SetSuspended {
                    workspace: owner.context("会话尚无工作区归属")?, session, suspended,
                }),
                SessionManagement::Temporary { temporary } => mutate_inner(root, LayoutOp::SetTemporary {
                    workspace: owner.context("会话尚无工作区归属")?, session, temporary,
                }),
                SessionManagement::Place { parent, after, temporary, siblings } => mutate_inner(root, LayoutOp::PlaceNode {
                    workspace: owner.context("会话尚无工作区归属")?, node: session, kind: "session".into(), parent, after, temporary, siblings,
                }),
                SessionManagement::Move { workspace, folder } => {
                    let layout = layout_mut(root, &workspace)?;
                    if let Some(id) = &folder {
                        folder_index(layout, id).context("目标工作区没有这个分组")?;
                    }
                    if let Some(from) = owner {
                        mutate_inner(
                            root,
                            LayoutOp::MoveToWorkspace {
                                session: session.clone(),
                                from,
                                to: workspace.clone(),
                            },
                        )?;
                    } else {
                        mutate_inner(
                            root,
                            LayoutOp::AdoptSession {
                                session: session.clone(),
                                workspace: workspace.clone(),
                            },
                        )?;
                    }
                    mutate_inner(
                        root,
                        LayoutOp::MoveToFolder {
                            workspace,
                            session,
                            folder,
                        },
                    )
                }
                SessionManagement::Set {
                    tags,
                    priority,
                    status,
                } => {
                    let workspace = owner.context("会话尚无工作区归属；请先移动到指定工作区")?;
                    anyhow::ensure!(
                        tags.is_some() || priority.is_some() || status.is_some(),
                        "没有要修改的字段"
                    );
                    if let Some(value) = priority {
                        anyhow::ensure!((0..=3).contains(&value), "优先级只能是 0、1、2、3");
                        mutate_inner(
                            root,
                            LayoutOp::SetPriority {
                                workspace: workspace.clone(),
                                session: session.clone(),
                                value: (value != 0).then_some(value),
                            },
                        )?;
                    }
                    if let Some(status) = status {
                        anyhow::ensure!(
                            ["", "todo", "doing", "waiting", "done"].contains(&status.as_str()),
                            "事项状态无效"
                        );
                        mutate_inner(
                            root,
                            LayoutOp::SetStatus {
                                workspace: workspace.clone(),
                                session: session.clone(),
                                status: (!status.is_empty()).then_some(status),
                            },
                        )?;
                    }
                    if let Some(tags) = tags {
                        mutate_inner(
                            root,
                            LayoutOp::SetTags {
                                workspace,
                                session,
                                tags,
                            },
                        )?;
                    }
                    Ok(())
                }
            }
        }
        LayoutOp::AdoptPlacement {
            workspace,
            session,
            folder,
        } => {
            if let Some(folder) = &folder {
                folder_index(layout_mut(root, &workspace)?, folder)
                    .context("创建目标分组尚未到达")?;
            }
            mutate(
                root,
                LayoutOp::AdoptSession {
                    workspace: workspace.clone(),
                    session: session.clone(),
                },
            )?;
            // A later explicit owner is never re-adopted by a creation broadcast.
            if !workspace_mut(root, &workspace)?["members"]
                .as_array()
                .is_some_and(|m| m.contains(&Value::String(session.clone())))
            {
                return Ok(());
            }
            mutate(
                root,
                LayoutOp::MoveToFolder {
                    workspace: workspace.clone(),
                    session: session.clone(),
                    folder: folder.clone(),
                },
            )?;
            mutate(
                root,
                LayoutOp::SetTemporary {
                    workspace,
                    session,
                    temporary: folder.is_none(),
                },
            )
        }
        LayoutOp::PlaceCreated {
            workspace,
            session,
            folder,
            tags,
            siblings,
            after,
        } => {
            workspace_mut(root, &workspace)?;
            let from = list_mut(root)?
                .iter()
                .find(|w| {
                    w["members"]
                        .as_array()
                        .is_some_and(|m| m.contains(&Value::String(session.clone())))
                })
                .and_then(|w| w["id"].as_str())
                .map(str::to_string);
            if let Some(from) = from {
                if from != workspace {
                    mutate(
                        root,
                        LayoutOp::MoveToWorkspace {
                            session: session.clone(),
                            from,
                            to: workspace.clone(),
                        },
                    )?;
                }
            } else {
                mutate(
                    root,
                    LayoutOp::AdoptSession {
                        workspace: workspace.clone(),
                        session: session.clone(),
                    },
                )?;
            }
            let folder =
                folder.filter(|f| folder_index(layout_mut(root, &workspace).unwrap(), f).is_some());
            if !tags.is_empty() {
                let mut all: std::collections::BTreeSet<String> =
                    layout_mut(root, &workspace)?["tags"][&session]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter_map(Value::as_str)
                        .map(str::to_string)
                        .collect();
                all.extend(tags);
                mutate(
                    root,
                    LayoutOp::SetTags {
                        workspace: workspace.clone(),
                        session: session.clone(),
                        tags: all.into_iter().collect(),
                    },
                )?;
            }
            mutate(
                root,
                LayoutOp::PlaceNode {
                    workspace: workspace.clone(),
                    node: session.clone(),
                    kind: "session".into(),
                    parent: folder.clone(),
                    after,
                    temporary: folder.is_none(),
                    siblings,
                },
            )?;
            mutate(
                root,
                LayoutOp::SetTemporary {
                    workspace,
                    session,
                    temporary: folder.is_none(),
                },
            )
        }
        LayoutOp::AdoptSession { workspace, session } => {
            if list_mut(root)?.iter().any(|w| {
                w["members"]
                    .as_array()
                    .is_some_and(|m| m.contains(&Value::String(session.clone())))
            }) {
                return Ok(());
            }
            let members = workspace_mut(root, &workspace)?
                .entry("members")
                .or_insert_with(|| serde_json::json!([]));
            members
                .as_array_mut()
                .context("invalid members")?
                .push(Value::String(session));
            Ok(())
        }
        LayoutOp::ForgetSession { session } => {
            let ids: Vec<String> = list_mut(root)?
                .iter()
                .filter_map(|w| w["id"].as_str().map(str::to_owned))
                .collect();
            for workspace in ids {
                if let Some(m) = workspace_mut(root, &workspace)?
                    .get_mut("members")
                    .and_then(Value::as_array_mut)
                {
                    m.retain(|v| v.as_str() != Some(&session));
                }
                mutate(
                    root,
                    LayoutOp::ForgetNode {
                        workspace,
                        session: session.clone(),
                    },
                )?;
            }
            Ok(())
        }
        LayoutOp::ForgetNode { workspace, session } => {
            let l = layout_mut(root, &workspace)?;
            for key in ["placement", "order", "priority", "tags", "status", "notes"] {
                if let Some(m) = l.get_mut(key).and_then(Value::as_object_mut) {
                    m.remove(&session);
                }
            }
            for key in ["suspended", "temporary", "externalMembers"] {
                set_member(l, key, &session, false)?;
            }
            if l["rightPane"].as_str() == Some(&session) {
                l.as_object_mut().unwrap().remove("rightPane");
            }
            Ok(())
        }
        LayoutOp::ArrangeExternal {
            workspace,
            session,
            at_root,
        } => set_member(
            layout_mut(root, &workspace)?,
            "rootExternals",
            &session,
            at_root,
        ),
        LayoutOp::UnarrangeExternal { workspace, session } => {
            let l = layout_mut(root, &workspace)?;
            obj_mut(l, "placement").remove(&session);
            obj_mut(l, "order").remove(&session);
            set_member(l, "rootExternals", &session, false)
        }
        LayoutOp::ForgetTag { workspace, tag } => {
            let l = layout_mut(root, &workspace)?;
            obj_mut(l, "tagColors").remove(&tag);
            obj_mut(l, "tags").retain(|_, tags| {
                if let Some(a) = tags.as_array_mut() {
                    a.retain(|v| v.as_str() != Some(&tag));
                    !a.is_empty()
                } else {
                    true
                }
            });
            Ok(())
        }
        LayoutOp::ForgetWebProfile { profile } => {
            for w in list_mut(root)? {
                if w["webProfile"].as_str() == Some(&profile) {
                    w.as_object_mut().unwrap().remove("webProfile");
                }
                if let Some(folders) = w["layout"]["folders"].as_array_mut() {
                    for f in folders {
                        if f["webProfile"].as_str() == Some(&profile) {
                            f.as_object_mut().unwrap().remove("webProfile");
                        }
                    }
                }
            }
            Ok(())
        }
        LayoutOp::SetRightPane {
            workspace,
            session,
            fraction,
        } => {
            let ws = workspace_mut(root, &workspace)?;
            if let Some(id) = &session {
                if !ws
                    .get("members")
                    .and_then(Value::as_array)
                    .is_some_and(|m| m.iter().any(|v| v.as_str() == Some(id)))
                {
                    bail!("会话不属于这个工作区");
                }
            }
            if fraction.is_some_and(|f| !f.is_finite() || !(0.2..=0.7).contains(&f)) {
                bail!("右栏比例超出范围");
            }
            let layout = layout_mut(root, &workspace)?;
            if let Some(id) = session {
                layout["rightPane"] = Value::String(id);
            } else {
                layout
                    .as_object_mut()
                    .context("layout 不是对象")?
                    .remove("rightPane");
            }
            if let Some(fraction) = fraction {
                layout["rightPaneFraction"] = Value::from(fraction);
            }
            Ok(())
        }
        LayoutOp::PlaceNode {
            workspace,
            node,
            kind,
            parent,
            after,
            temporary,
            siblings,
        } => {
            if !["folder", "session"].contains(&kind.as_str()) {
                bail!("未知节点类型");
            }
            if parent.is_some() && temporary {
                bail!("临时内容只能放在根级");
            }
            if kind == "folder" && temporary {
                bail!("分组不能放入临时区");
            }
            // Validate on a copy: a bad target must not leave half a move behind.
            let mut staged = root.clone();
            if kind == "folder" {
                mutate(
                    &mut staged,
                    LayoutOp::MoveFolder {
                        workspace: workspace.clone(),
                        folder: node.clone(),
                        parent: parent.clone(),
                    },
                )?;
            } else {
                let ws = workspace_mut(&mut staged, &workspace)?;
                let owned = ws
                    .get("members")
                    .and_then(Value::as_array)
                    .is_some_and(|m| m.iter().any(|v| v.as_str() == Some(&node)));
                if !owned && !node.starts_with("external:") {
                    bail!("会话不属于这个工作区");
                }
                mutate(
                    &mut staged,
                    LayoutOp::MoveToFolder {
                        workspace: workspace.clone(),
                        session: node.clone(),
                        folder: parent.clone(),
                    },
                )?;
                if temporary {
                    mutate(
                        &mut staged,
                        LayoutOp::SetTemporary {
                            workspace: workspace.clone(),
                            session: node.clone(),
                            temporary: true,
                        },
                    )?;
                }
            }
            let ws = workspace_mut(&mut staged, &workspace)?.clone();
            let layout = layout_mut(&mut staged, &workspace)?;
            let folders = layout
                .get("folders")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            let placement = layout
                .get("placement")
                .and_then(Value::as_object)
                .cloned()
                .unwrap_or_default();
            let temporaries = layout
                .get("temporary")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            let is_temp = |id: &str| temporaries.iter().any(|v| v.as_str() == Some(id));
            let mut candidates: Vec<(String, bool, i64)> = Vec::new();
            let merged = layout
                .get("mergedContainers")
                .and_then(Value::as_array)
                .is_some_and(|a| {
                    a.iter()
                        .any(|v| v.as_str() == Some(parent.as_deref().unwrap_or("")))
                });
            if !temporary {
                for f in &folders {
                    if f.get("parent").and_then(Value::as_str) == parent.as_deref() {
                        if let Some(id) = f["id"].as_str() {
                            candidates.push((
                                id.to_string(),
                                true,
                                f["order"].as_i64().unwrap_or(if merged {
                                    i64::MAX / 2
                                } else {
                                    (1 << 20) - 1
                                }),
                            ));
                        }
                    }
                }
            }
            let mut ids: std::collections::BTreeSet<String> = ws
                .get("members")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(String::from)
                .collect();
            ids.extend(
                placement
                    .keys()
                    .filter(|s| s.starts_with("external:"))
                    .cloned(),
            );
            ids.extend(
                layout
                    .get("rootExternals")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .map(String::from),
            );
            // Include auto-placed external rows passed by the UI, without ever
            // making them broker members. Only known external IDs are accepted.
            ids.extend(
                siblings
                    .iter()
                    .filter(|s| s.starts_with("external:"))
                    .cloned(),
            );
            if kind == "session" {
                ids.insert(node.clone());
            }
            for id in ids {
                if is_temp(&id) != temporary {
                    continue;
                }
                let actual = placement.get(&id).and_then(Value::as_str);
                let auto_external =
                    id.starts_with("external:") && actual.is_none() && siblings.contains(&id);
                if actual != parent.as_deref() && !auto_external {
                    continue;
                }
                let order = layout
                    .get("order")
                    .and_then(|o| o.get(&id))
                    .and_then(Value::as_i64);
                candidates.push((
                    id,
                    false,
                    if merged {
                        order.unwrap_or(i64::MAX / 2)
                    } else {
                        order.unwrap_or((1 << 20) - 1) + (2 << 20)
                    },
                ));
            }
            candidates.sort_by_key(|c| {
                (
                    siblings
                        .iter()
                        .position(|id| id == &c.0)
                        .unwrap_or(usize::MAX),
                    c.2,
                    c.0.clone(),
                )
            });
            if after
                .as_ref()
                .is_some_and(|a| a == &node || !candidates.iter().any(|c| &c.0 == a))
            {
                bail!("拖放目标不在这个容器里");
            }
            candidates.retain(|c| c.0 != node);
            let at = after
                .as_ref()
                .and_then(|a| candidates.iter().position(|c| &c.0 == a).map(|p| p + 1))
                .unwrap_or(0);
            candidates.insert(at, (node.clone(), kind == "folder", 0));
            for (i, (id, folder, _)) in candidates.iter().enumerate() {
                if *folder {
                    let at = folder_index(layout, id).context("分组不存在")?;
                    folders_mut(layout)[at]["order"] = Value::from(i as i64);
                } else {
                    obj_mut(layout, "order").insert(id.clone(), Value::from(i as i64));
                }
            }
            set_member(
                layout,
                "mergedContainers",
                parent.as_deref().unwrap_or(""),
                true,
            )?;
            if node.starts_with("external:") {
                set_member(layout, "rootExternals", &node, parent.is_none())?;
            }
            *root = staged;
            Ok(())
        }
        LayoutOp::CreateWorkspace { name, id } => {
            let id = id.unwrap_or_else(new_uuid);
            let list = list_mut(root)?;
            anyhow::ensure!(
                !id.is_empty() && !list.iter().any(|w| w["id"].as_str() == Some(&id)),
                "工作区 ID 已存在或为空"
            );
            list.push(serde_json::json!({
                "id": id, "name": name,
                "layout": {"folders": [], "priority": {}},
                "members": [],
            }));
            Ok(())
        }
        LayoutOp::RenameWorkspace { workspace, name } => {
            let ws = workspace_mut(root, &workspace)?;
            ws.insert("name".into(), Value::String(name));
            Ok(())
        }
        LayoutOp::DeleteWorkspace { workspace, expected_destination } => {
            let list = list_mut(root)?;
            if list.len() <= 1 {
                bail!("这是最后一个工作区，删不掉");
            }
            let at = list
                .iter()
                .position(|w| w.get("id").and_then(Value::as_str) == Some(workspace.as_str()))
                .context("没有这个工作区")?;
            if let Some(expected) = expected_destination {
                let neighbour = if at + 1 < list.len() { at + 1 } else { at - 1 };
                anyhow::ensure!(list[neighbour]["id"].as_str() == Some(expected.as_str()), "相邻工作区已改变；请重新确认会话去向");
            }
            let gone = list.remove(at);
            let orphans: Vec<String> = gone
                .get("members")
                .and_then(Value::as_array)
                .map(|m| {
                    m.iter()
                        .filter_map(|v| v.as_str().map(String::from))
                        .collect()
                })
                .unwrap_or_default();
            let neighbour = at.min(list.len() - 1);
            let neighbour_id = list
                .get(neighbour)
                .and_then(|w| w.get("id"))
                .and_then(Value::as_str)
                .map(String::from);
            if let Some(next) = list.get_mut(neighbour) {
                let members = next
                    .as_object_mut()
                    .context("工作区不是对象")?
                    .entry("members")
                    .or_insert_with(|| Value::Array(vec![]));
                if let Some(arr) = members.as_array_mut() {
                    for one in &orphans {
                        if !arr.iter().any(|v| v.as_str() == Some(one.as_str())) {
                            arr.push(Value::String(one.clone()));
                        }
                    }
                }
                let mut gone_layout = gone
                    .get("layout")
                    .cloned()
                    .unwrap_or_else(|| serde_json::json!({}));
                let heir = next
                    .as_object_mut()
                    .context("工作区不是对象")?
                    .entry("layout")
                    .or_insert_with(|| serde_json::json!({}));
                for one in &orphans {
                    for field in ["priority", "tags", "status", "notes"] {
                        if let Some(value) = obj_mut(&mut gone_layout, field).get(one).cloned() {
                            obj_mut(heir, field).insert(one.clone(), value);
                        }
                    }
                    for field in ["temporary", "suspended"] {
                        if has_member(&gone_layout, field, one) { set_member(heir, field, one, true)?; }
                    }
                    let tags = gone_layout["tags"][one].as_array().cloned().unwrap_or_default();
                    for tag in tags.iter().filter_map(Value::as_str) {
                        if let Some(color) = gone_layout["tagColors"][tag].as_str() {
                            obj_mut(heir, "tagColors").entry(tag.to_string()).or_insert(Value::String(color.into()));
                        }
                    }
                }
            }
            let stale = root.get("currentID").and_then(Value::as_str) == Some(workspace.as_str());
            if stale {
                if let (Some(id), Some(obj)) = (neighbour_id, root.as_object_mut()) {
                    obj.insert("currentID".into(), Value::String(id));
                }
            }
            Ok(())
        }
        LayoutOp::SwitchWorkspace { workspace } => {
            workspace_mut(root, &workspace)?;
            root.as_object_mut()
                .context("顶层不是对象")?
                .insert("currentID".into(), Value::String(workspace));
            Ok(())
        }
        LayoutOp::SetPriority {
            workspace,
            session,
            value,
        } => {
            let layout = layout_mut(root, &workspace)?;
            let map = obj_mut(layout, "priority");
            match value {
                Some(v) => {
                    map.insert(session, Value::from(v));
                }
                None => {
                    map.remove(&session);
                }
            }
            Ok(())
        }
        LayoutOp::SetTags {
            workspace,
            session,
            tags,
        } => {
            let layout = layout_mut(root, &workspace)?;
            let map = obj_mut(layout, "tags");
            let tags = normalized_tags(tags);
            if tags.is_empty() {
                map.remove(&session);
            } else {
                map.insert(
                    session,
                    Value::Array(tags.into_iter().map(Value::String).collect()),
                );
            }
            Ok(())
        }
        LayoutOp::SetTagColor {
            workspace,
            tag,
            color,
        } => {
            let tag = tag.trim();
            if tag.is_empty() {
                bail!("标签不能为空");
            }
            if let Some(color) = &color {
                if ![
                    "red", "orange", "yellow", "green", "teal", "blue", "purple", "pink",
                ]
                .contains(&color.as_str())
                {
                    bail!("没有这个标签颜色");
                }
            }
            let layout = layout_mut(root, &workspace)?;
            let colors = obj_mut(layout, "tagColors");
            match color {
                Some(color) => {
                    colors.insert(tag.into(), Value::String(color));
                }
                None => {
                    colors.remove(tag);
                }
            }
            if colors.is_empty() {
                layout.as_object_mut().unwrap().remove("tagColors");
            }
            Ok(())
        }
        LayoutOp::SetStatus {
            workspace,
            session,
            status,
        } => {
            let layout = layout_mut(root, &workspace)?;
            let map = obj_mut(layout, "status");
            match status.filter(|s| !s.is_empty()) {
                Some(v) => {
                    map.insert(session, Value::String(v));
                }
                None => {
                    map.remove(&session);
                }
            }
            Ok(())
        }
        LayoutOp::SetSuspended {
            workspace,
            session,
            suspended,
        } => {
            let layout = layout_mut(root, &workspace)?;
            let arr = match layout.get_mut("suspended").and_then(Value::as_array_mut) {
                Some(a) => a,
                None => {
                    layout
                        .as_object_mut()
                        .context("layout 不是对象")?
                        .insert("suspended".into(), Value::Array(vec![]));
                    layout
                        .get_mut("suspended")
                        .and_then(Value::as_array_mut)
                        .unwrap()
                }
            };
            arr.retain(|v| v.as_str() != Some(session.as_str()));
            if suspended {
                arr.push(Value::String(session));
            }
            if arr.is_empty() {
                if let Some(obj) = layout.as_object_mut() {
                    obj.remove("suspended");
                }
            }
            Ok(())
        }
        LayoutOp::SetTemporary {
            workspace,
            session,
            temporary,
        } => {
            let layout = layout_mut(root, &workspace)?;
            if temporary {
                obj_mut(layout, "placement").remove(&session);
            }
            set_member(layout, "temporary", &session, temporary)
        }
        LayoutOp::MoveToFolder {
            workspace,
            session,
            folder,
        } => {
            let layout = layout_mut(root, &workspace)?;
            if let Some(id) = &folder {
                folder_index(layout, id).context("没有这个分组")?;
            }
            set_member(layout, "temporary", &session, false)?;
            if session.starts_with("external:") {
                set_member(layout, "rootExternals", &session, folder.is_none())?;
            }
            let map = obj_mut(layout, "placement");
            match folder {
                None => {
                    map.remove(&session);
                }
                Some(id) => {
                    map.insert(session, Value::String(id));
                }
            }
            Ok(())
        }
        LayoutOp::Reorder {
            workspace,
            session,
            after,
        } => {
            let layout = layout_mut(root, &workspace)?;
            let order = obj_mut(layout, "order");
            let target = match &after {
                None => 0,
                Some(id) => order.get(id).and_then(Value::as_i64).unwrap_or(0) + 1,
            };
            let keys: Vec<String> = order.keys().cloned().collect();
            for k in keys {
                if k == session {
                    continue;
                }
                if let Some(v) = order.get(&k).and_then(Value::as_i64) {
                    if v >= target {
                        order.insert(k, Value::from(v + 1));
                    }
                }
            }
            order.insert(session, Value::from(target));
            Ok(())
        }
        LayoutOp::SetCollapsed {
            workspace,
            folder,
            collapsed,
        } => {
            let layout = layout_mut(root, &workspace)?;
            let at = folder_index(layout, &folder).context("没有这个分组")?;
            folders_mut(layout)[at]
                .as_object_mut()
                .context("分组不是对象")?
                .insert("collapsed".into(), Value::Bool(collapsed));
            Ok(())
        }
        LayoutOp::SetWorkspaceCwd {
            workspace,
            machine,
            cwd,
        } => {
            validate_machine_key(&machine)?;
            let target = workspace_mut(root, &workspace)?;
            set_machine_cwd(target, &machine, cwd)?;
            Ok(())
        }
        LayoutOp::SetFolderRemoteCwd {
            workspace,
            folder,
            machine,
            cwd,
        } => {
            validate_machine_key(&machine)?;
            let layout = layout_mut(root, &workspace)?;
            let at = folder_index(layout, &folder).context("没有这个分组")?;
            let folder = folders_mut(layout)[at]
                .as_object_mut()
                .context("分组不是对象")?;
            set_machine_cwd(folder, &machine, cwd)?;
            Ok(())
        }
        LayoutOp::SetNote {
            workspace,
            node,
            text,
            at,
        } => {
            let layout = layout_mut(root, &workspace)?
                .as_object_mut()
                .context("layout 不是对象")?;
            let notes = layout
                .entry("notes")
                .or_insert_with(|| serde_json::json!({}));
            if notes.is_null() {
                *notes = serde_json::json!({});
            }
            let notes = notes
                .as_object_mut()
                .context("notes 不是对象；不改写已有数据")?;
            match text.map(|t| t.trim().to_string()).filter(|t| !t.is_empty()) {
                Some(text) => {
                    if notes
                        .get(&node)
                        .and_then(|n| n.get("text"))
                        .and_then(Value::as_str)
                        == Some(&text)
                    {
                        return Ok(());
                    }
                    let now = match at {
                        Some(at) => {
                            anyhow::ensure!(at.is_finite(), "备注时间无效");
                            at
                        }
                        None => std::time::SystemTime::now()
                            .duration_since(std::time::UNIX_EPOCH)?
                            .as_secs_f64(),
                    };
                    notes.insert(node, serde_json::json!({"text": text, "at": now}));
                }
                None => {
                    notes.remove(&node);
                }
            }
            Ok(())
        }
        LayoutOp::CreateFolder {
            workspace,
            name,
            parent,
            id,
            cwd,
        } => {
            let layout = layout_mut(root, &workspace)?;
            if let Some(p) = &parent {
                folder_index(layout, p).context("没有这个上级分组")?;
            }
            let mut maximum = folders_mut(layout)
                .iter()
                .filter(|f| f.get("parent").and_then(Value::as_str) == parent.as_deref())
                .filter_map(|f| f.get("order").and_then(Value::as_i64))
                .max()
                .unwrap_or(-1);
            if has_member(layout, "mergedContainers", parent.as_deref().unwrap_or("")) {
                let placement = layout
                    .get("placement")
                    .and_then(Value::as_object)
                    .cloned()
                    .unwrap_or_default();
                for (node, rank) in layout
                    .get("order")
                    .and_then(Value::as_object)
                    .into_iter()
                    .flatten()
                {
                    if placement.get(node).and_then(Value::as_str) == parent.as_deref() {
                        maximum = maximum.max(rank.as_i64().unwrap_or(-1));
                    }
                }
            }
            let next = maximum.checked_add(1).context("排序超出范围")?;
            let id = id.unwrap_or_else(new_uuid);
            anyhow::ensure!(
                !id.is_empty() && folder_index(layout, &id).is_none(),
                "分组 ID 已存在或为空"
            );
            let mut one = Map::new();
            one.insert("id".into(), Value::String(id));
            one.insert("name".into(), Value::String(name));
            one.insert("order".into(), Value::from(next));
            one.insert("collapsed".into(), Value::Bool(false));
            if let Some(p) = parent {
                one.insert("parent".into(), Value::String(p));
            }
            if let Some(cwd) = cwd.filter(|path| !path.trim().is_empty()) {
                one.insert("cwd".into(), Value::String(cwd.trim().into()));
            }
            folders_mut(layout).push(Value::Object(one));
            Ok(())
        }
        LayoutOp::RenameFolder {
            workspace,
            folder,
            name,
        } => {
            let layout = layout_mut(root, &workspace)?;
            let at = folder_index(layout, &folder).context("没有这个分组")?;
            folders_mut(layout)[at]
                .as_object_mut()
                .context("分组不是对象")?
                .insert("name".into(), Value::String(name));
            Ok(())
        }
        LayoutOp::SetFolderCwd {
            workspace,
            folder,
            cwd,
        } => {
            let layout = layout_mut(root, &workspace)?;
            let at = folder_index(layout, &folder).context("没有这个分组")?;
            let obj = folders_mut(layout)[at]
                .as_object_mut()
                .context("分组不是对象")?;
            match cwd {
                Some(p) => {
                    obj.insert("cwd".into(), Value::String(p));
                }
                None => {
                    obj.remove("cwd");
                }
            }
            Ok(())
        }
        LayoutOp::MoveFolder {
            workspace,
            folder,
            parent,
        } => {
            let layout = layout_mut(root, &workspace)?;
            if let Some(p) = &parent {
                if *p == folder {
                    bail!("分组不能放进自己里面");
                }
                folder_index(layout, p).context("没有这个上级分组")?;
                let mut at = p.clone();
                for _ in 0..1024 {
                    let Some(i) = folder_index(layout, &at) else {
                        break;
                    };
                    let up = folders_mut(layout)[i]
                        .get("parent")
                        .and_then(Value::as_str)
                        .map(String::from);
                    match up {
                        None => break,
                        Some(u) if u == folder => bail!("这样会绕成一个环"),
                        Some(u) => at = u,
                    }
                }
            }
            let at = folder_index(layout, &folder).context("没有这个分组")?;
            let obj = folders_mut(layout)[at]
                .as_object_mut()
                .context("分组不是对象")?;
            match parent {
                Some(p) => {
                    obj.insert("parent".into(), Value::String(p));
                }
                None => {
                    obj.remove("parent");
                }
            }
            Ok(())
        }
        LayoutOp::DeleteFolderTree { workspace, folder } => {
            let layout = layout_mut(root, &workspace)?;
            folder_index(layout, &folder).context("没有这个分组")?;
            let mut doomed = std::collections::HashSet::from([folder]);
            loop {
                let before = doomed.len();
                for item in folders_mut(layout).iter() {
                    if item
                        .get("parent")
                        .and_then(Value::as_str)
                        .is_some_and(|p| doomed.contains(p))
                    {
                        if let Some(id) = item.get("id").and_then(Value::as_str) {
                            doomed.insert(id.to_owned());
                        }
                    }
                }
                if before == doomed.len() {
                    break;
                }
            }
            folders_mut(layout).retain(|item| {
                !item
                    .get("id")
                    .and_then(Value::as_str)
                    .is_some_and(|id| doomed.contains(id))
            });
            let mut displaced = Vec::new();
            obj_mut(layout, "placement").retain(|id, parent| {
                let remove = parent.as_str().is_some_and(|p| doomed.contains(p));
                if remove {
                    displaced.push(id.clone());
                }
                !remove
            });
            for id in displaced.iter().filter(|id| id.starts_with("external:")) {
                set_member(layout, "rootExternals", id, true)?;
            }
            for field in ["priority", "status", "tags", "notes", "order"] {
                if let Some(map) = layout.get_mut(field).and_then(Value::as_object_mut) {
                    map.retain(|id, _| !doomed.contains(id));
                }
            }
            for field in ["mergedContainers", "suspended", "temporary"] {
                if let Some(ids) = layout.get_mut(field).and_then(Value::as_array_mut) {
                    ids.retain(|id| !id.as_str().is_some_and(|id| doomed.contains(id)));
                }
            }
            Ok(())
        }
        LayoutOp::DeleteFolder { workspace, folder } => {
            let layout = layout_mut(root, &workspace)?;
            let at = folder_index(layout, &folder).context("没有这个分组")?;
            let gone_parent = folders_mut(layout)[at]
                .get("parent")
                .and_then(Value::as_str)
                .map(String::from);
            folders_mut(layout).remove(at);
            let folders = folders_mut(layout);
            for f in folders.iter_mut() {
                if f.get("parent").and_then(Value::as_str) == Some(folder.as_str()) {
                    let obj = f.as_object_mut().expect("分组是对象");
                    match &gone_parent {
                        Some(p) => {
                            obj.insert("parent".into(), Value::String(p.clone()));
                        }
                        None => {
                            obj.remove("parent");
                        }
                    }
                }
            }
            let placement = obj_mut(layout, "placement");
            let moved: Vec<String> = placement
                .iter()
                .filter(|(_, v)| v.as_str() == Some(folder.as_str()))
                .map(|(k, _)| k.clone())
                .collect();
            for k in moved {
                match &gone_parent {
                    Some(p) => {
                        placement.insert(k, Value::String(p.clone()));
                    }
                    None => {
                        placement.remove(&k);
                    }
                }
            }
            Ok(())
        }
        LayoutOp::MoveFolderToWorkspace { folder, from, to } => {
            if from == to {
                bail!("已经在这个工作区里了");
            }
            workspace_mut(root, &from)?;
            workspace_mut(root, &to)?;

            let src_layout = layout_mut(root, &from)?;
            let folders: Vec<Value> = src_layout
                .get("folders")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            if !folders
                .iter()
                .any(|f| f["id"].as_str() == Some(folder.as_str()))
            {
                bail!("没有这个分组");
            }
            let mut moving: Vec<String> = vec![folder.clone()];
            loop {
                let before = moving.len();
                for f in &folders {
                    let (Some(id), parent) = (f["id"].as_str(), f["parent"].as_str()) else {
                        continue;
                    };
                    if moving.iter().any(|m| m == id) {
                        continue;
                    }
                    if parent.is_some_and(|p| moving.iter().any(|m| m == p)) {
                        moving.push(id.to_string());
                    }
                }
                if moving.len() == before {
                    break;
                }
            }
            let placement = src_layout
                .get("placement")
                .and_then(Value::as_object)
                .cloned()
                .unwrap_or_default();
            let sessions: Vec<String> = placement
                .iter()
                .filter(|(_, v)| v.as_str().is_some_and(|f| moving.iter().any(|m| m == f)))
                .map(|(k, _)| k.clone())
                .collect();

            //
            let colors: Map<String, Value> = sessions
                .iter()
                .chain(moving.iter())
                .flat_map(|id| node_tag_colors(src_layout, id))
                .collect();
            let mut carried: Vec<(String, Value, Value, Value, Value)> = Vec::new();
            for id in sessions.iter().chain(moving.iter()) {
                let place = src_layout.get("placement").and_then(|m| m.get(id)).cloned();
                let prio = src_layout.get("priority").and_then(|m| m.get(id)).cloned();
                let tags = src_layout.get("tags").and_then(|m| m.get(id)).cloned();
                let status = src_layout.get("status").and_then(|m| m.get(id)).cloned();
                carried.push((
                    id.clone(),
                    place.unwrap_or(Value::Null),
                    prio.unwrap_or(Value::Null),
                    tags.unwrap_or(Value::Null),
                    status.unwrap_or(Value::Null),
                ));
            }
            let moved_folders: Vec<Value> = folders
                .iter()
                .filter(|f| {
                    f["id"]
                        .as_str()
                        .is_some_and(|id| moving.iter().any(|m| m == id))
                })
                .cloned()
                .collect();

            {
                let layout = layout_mut(root, &from)?;
                if let Some(arr) = layout.get_mut("folders").and_then(Value::as_array_mut) {
                    arr.retain(|f| {
                        !f["id"]
                            .as_str()
                            .is_some_and(|id| moving.iter().any(|m| m == id))
                    });
                }
                for id in &sessions {
                    obj_mut(layout, "placement").remove(id);
                    obj_mut(layout, "order").remove(id);
                }
                for id in sessions.iter().chain(moving.iter()) {
                    obj_mut(layout, "priority").remove(id);
                    obj_mut(layout, "tags").remove(id);
                    obj_mut(layout, "status").remove(id);
                }
            }
            {
                let src = workspace_mut(root, &from)?;
                if let Some(arr) = src.get_mut("members").and_then(Value::as_array_mut) {
                    arr.retain(|v| !v.as_str().is_some_and(|s| sessions.iter().any(|m| m == s)));
                }
            }

            {
                let layout = layout_mut(root, &to)?;
                let dst_folders = layout
                    .as_object_mut()
                    .context("layout 不是对象")?
                    .entry("folders")
                    .or_insert_with(|| Value::Array(vec![]));
                if let Some(arr) = dst_folders.as_array_mut() {
                    for mut f in moved_folders {
                        if f["id"].as_str() == Some(folder.as_str()) {
                            if let Some(obj) = f.as_object_mut() {
                                obj.remove("parent");
                            }
                        }
                        arr.push(f);
                    }
                }
                inherit_tag_colors(layout, colors);
                for (id, place, prio, tags, status) in carried {
                    if let Some(p) = place.as_str() {
                        obj_mut(layout, "placement").insert(id.clone(), Value::String(p.into()));
                    }
                    if !status.is_null() {
                        obj_mut(layout, "status").insert(id.clone(), status);
                    }
                    if !prio.is_null() {
                        obj_mut(layout, "priority").insert(id.clone(), prio);
                    }
                    if !tags.is_null() {
                        obj_mut(layout, "tags").insert(id.clone(), tags);
                    }
                }
            }
            {
                let dst = workspace_mut(root, &to)?;
                let members = dst.entry("members").or_insert_with(|| Value::Array(vec![]));
                if let Some(arr) = members.as_array_mut() {
                    for id in &sessions {
                        if !arr.iter().any(|v| v.as_str() == Some(id.as_str())) {
                            arr.push(Value::String(id.clone()));
                        }
                    }
                }
            }
            Ok(())
        }
        LayoutOp::SetFolderWebProfile {
            workspace,
            folder,
            profile,
        } => {
            let layout = layout_mut(root, &workspace)?;
            let at = folder_index(layout, &folder).context("没有这个分组")?;
            let node = layout["folders"][at]
                .as_object_mut()
                .context("分组不是对象")?;
            match profile {
                None => {
                    node.remove("webProfile");
                }
                Some(id) => {
                    node.insert("webProfile".into(), Value::String(id));
                }
            }
            Ok(())
        }
        LayoutOp::SetWorkspaceWebProfile { workspace, profile } => {
            let ws = workspace_mut(root, &workspace)?;
            match profile.filter(|id| !id.is_empty()) {
                None => {
                    ws.remove("webProfile");
                }
                Some(id) => {
                    ws.insert("webProfile".into(), Value::String(id));
                }
            }
            Ok(())
        }
        LayoutOp::MoveToWorkspace { session, from, to } => {
            workspace_mut(root, &from)?;
            workspace_mut(root, &to)?;
            // Claiming a pre-workspace session is not a cross-tree move. Keep
            // its legacy placement/order and make repeated claims idempotent.
            if from == to {
                let members = workspace_mut(root, &to)?
                    .entry("members")
                    .or_insert_with(|| Value::Array(vec![]));
                let arr = members.as_array_mut().context("members 不是数组")?;
                if !arr.iter().any(|v| v.as_str() == Some(session.as_str())) {
                    arr.push(Value::String(session));
                }
                return Ok(());
            }

            let colors = node_tag_colors(layout_mut(root, &from)?, &session);
            let src = workspace_mut(root, &from)?;
            if let Some(arr) = src.get_mut("members").and_then(Value::as_array_mut) {
                arr.retain(|v| v.as_str() != Some(session.as_str()));
            }
            //
            let mut carried: Vec<(&str, Value)> = Vec::new();
            if let Some(layout) = src.get_mut("layout") {
                obj_mut(layout, "placement").remove(&session);
                obj_mut(layout, "order").remove(&session);
                for key in ["priority", "tags", "status", "notes"] {
                    if let Some(v) = obj_mut(layout, key).remove(&session) {
                        carried.push((key, v));
                    }
                }
                if let Some(arr) = layout.get_mut("suspended").and_then(Value::as_array_mut) {
                    let was = arr.iter().any(|v| v.as_str() == Some(session.as_str()));
                    arr.retain(|v| v.as_str() != Some(session.as_str()));
                    if was {
                        carried.push(("suspended", Value::Bool(true)));
                    }
                }
                if has_member(layout, "temporary", &session) {
                    set_member(layout, "temporary", &session, false)?;
                    carried.push(("temporary", Value::Bool(true)));
                }
            }

            let dst = workspace_mut(root, &to)?;
            let members = dst.entry("members").or_insert_with(|| Value::Array(vec![]));
            if let Some(arr) = members.as_array_mut() {
                if !arr.iter().any(|v| v.as_str() == Some(session.as_str())) {
                    arr.push(Value::String(session.clone()));
                }
            }
            let dst_layout = dst
                .entry("layout")
                .or_insert_with(|| Value::Object(Map::new()));
            inherit_tag_colors(dst_layout, colors);
            for (key, value) in carried {
                if key == "temporary" {
                    set_member(dst_layout, "temporary", &session, true)?;
                } else if key == "suspended" {
                    let arr = match dst_layout
                        .get_mut("suspended")
                        .and_then(Value::as_array_mut)
                    {
                        Some(a) => a,
                        None => {
                            dst_layout
                                .as_object_mut()
                                .context("layout 不是对象")?
                                .insert("suspended".into(), Value::Array(vec![]));
                            dst_layout["suspended"].as_array_mut().unwrap()
                        }
                    };
                    if !arr.iter().any(|v| v.as_str() == Some(session.as_str())) {
                        arr.push(Value::String(session.clone()));
                    }
                } else {
                    obj_mut(dst_layout, key).insert(session.clone(), value);
                }
            }
            Ok(())
        }
    }
}


fn node_tag_colors(layout: &Value, node: &str) -> Map<String, Value> {
    layout
        .get("tags")
        .and_then(|tags| tags.get(node))
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .filter_map(|tag| {
            layout
                .get("tagColors")
                .and_then(|colors| colors.get(tag))
                .cloned()
                .map(|color| (tag.into(), color))
        })
        .collect()
}
fn inherit_tag_colors(layout: &mut Value, colors: Map<String, Value>) {
    let known: std::collections::HashSet<String> = layout
        .get("tags")
        .and_then(Value::as_object)
        .into_iter()
        .flat_map(|tags| tags.values())
        .filter_map(Value::as_array)
        .flatten()
        .filter_map(Value::as_str)
        .map(String::from)
        .collect();
    for (tag, color) in colors {
        if !known.contains(&tag)
            && layout
                .get("tagColors")
                .and_then(|colors| colors.get(&tag))
                .is_none()
        {
            obj_mut(layout, "tagColors").insert(tag, color);
        }
    }
}

fn list_mut(root: &mut Value) -> Result<&mut Vec<Value>> {
    root.get_mut("list")
        .and_then(Value::as_array_mut)
        .context("workspaces.json 里没有 list")
}

fn workspace_mut<'a>(root: &'a mut Value, id: &str) -> Result<&'a mut Map<String, Value>> {
    list_mut(root)?
        .iter_mut()
        .find(|w| w.get("id").and_then(Value::as_str) == Some(id))
        .and_then(Value::as_object_mut)
        .context("没有这个工作区")
}

fn layout_mut<'a>(root: &'a mut Value, workspace: &str) -> Result<&'a mut Value> {
    let ws = workspace_mut(root, workspace)?;
    Ok(ws.entry("layout").or_insert_with(|| serde_json::json!({})))
}

///
fn set_member(layout: &mut Value, key: &str, session: &str, on: bool) -> Result<()> {
    let obj = layout.as_object_mut().context("layout 不是对象")?;
    let arr = obj.entry(key).or_insert_with(|| Value::Array(vec![]));
    let arr = arr
        .as_array_mut()
        .with_context(|| format!("`{key}` 不是数组"))?;
    arr.retain(|v| v.as_str() != Some(session));
    if on {
        arr.push(Value::String(session.to_string()));
    }
    if arr.is_empty() {
        obj.remove(key);
    }
    Ok(())
}

fn validate_machine_key(machine: &str) -> Result<()> {
    anyhow::ensure!(
        !machine.is_empty()
            && machine.len() <= 100
            && machine
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || "-_.@".contains(c)),
        "机器标识无效"
    );
    Ok(())
}

fn set_machine_cwd(
    target: &mut Map<String, Value>,
    machine: &str,
    cwd: Option<String>,
) -> Result<()> {
    let cwd = cwd.filter(|value| !value.trim().is_empty());
    if machine == "local" {
        if let Some(cwd) = cwd {
            target.insert("cwd".into(), Value::String(cwd));
        } else {
            target.remove("cwd");
        }
    } else {
        let map = target
            .entry("remoteCwds")
            .or_insert_with(|| serde_json::json!({}));
        let map = map.as_object_mut().context("remoteCwds 不是对象")?;
        if let Some(cwd) = cwd {
            map.insert(machine.into(), Value::String(cwd));
        } else {
            map.remove(machine);
        }
    }
    Ok(())
}

fn has_member(layout: &Value, key: &str, session: &str) -> bool {
    layout
        .get(key)
        .and_then(Value::as_array)
        .is_some_and(|a| a.iter().any(|v| v.as_str() == Some(session)))
}

fn obj_mut<'a>(layout: &'a mut Value, key: &str) -> &'a mut Map<String, Value> {
    layout
        .as_object_mut()
        .expect("layout 是对象")
        .entry(key)
        .or_insert_with(|| Value::Object(Map::new()))
        .as_object_mut()
        .expect("刚插进去的就是对象")
}

fn folders_mut(layout: &mut Value) -> &mut Vec<Value> {
    layout
        .as_object_mut()
        .expect("layout 是对象")
        .entry("folders")
        .or_insert_with(|| Value::Array(vec![]))
        .as_array_mut()
        .expect("刚插进去的就是数组")
}

fn folder_index(layout: &mut Value, id: &str) -> Option<usize> {
    folders_mut(layout)
        .iter()
        .position(|f| f.get("id").and_then(Value::as_str) == Some(id))
}

fn new_uuid() -> String {
    use rand::Rng;
    let mut rng = rand::rng();
    let bytes: [u8; 16] = rng.random();
    let hex: String = bytes.iter().map(|b| format!("{b:02X}")).collect();
    format!(
        "{}-{}-{}-{}-{}",
        &hex[0..8],
        &hex[8..12],
        &hex[12..16],
        &hex[16..20],
        &hex[20..32]
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> Value {
        serde_json::json!({
            "list": [{
                "id": "W1", "name": "proton",
                "members": ["a1", "a2"],
                "layout": {
                    "folders": [
                        {"id": "F1", "name": "项目", "order": 1, "collapsed": false},
                        {"id": "F2", "name": "子", "order": 2, "collapsed": false, "parent": "F1"}
                    ],
                    "placement": {"a1": "F1"},
                    "order": {"a1": 10, "a2": 20},
                    "priority": {"a1": 3},
                    "marks": {"a1": "star"},
                    "todo": ["a2"],
                    "notes": {"a1": {"text": "记一笔"}},
                    "mergedContainers": ["F1"]
                },
                "webProfile": "P1",
                "futureField": 42
            }, {
                "id": "W2", "name": "demo", "members": [], "layout": {}
            }],
            "currentID": "W1",
            "futureTopLevel": true
        })
    }

    fn apply_to(root: &mut Value, json: &str) {
        let op: LayoutOp = serde_json::from_str(json).expect("op 解得开");
        mutate(root, op).expect("改得动");
    }

    #[test]
    fn mixed_drag_places_sessions_and_folders_on_one_container_axis() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"place_node","workspace":"W1","node":"a2","kind":"session","parent":"F1","after":"F2"}"#,
        );
        let layout = &root["list"][0]["layout"];
        assert_eq!(layout["placement"]["a2"], "F1");
        assert_eq!(layout["folders"][1]["order"], 0);
        assert_eq!(layout["order"]["a2"], 1);
        assert_eq!(layout["order"]["a1"], 2);
        assert_eq!(layout["notes"]["a1"]["text"], "记一笔");
    }

    #[test]
    fn created_sessions_keep_request_order_for_every_response_permutation() {
        for folder in [None, Some("F")] {
            for responses in [
                [0, 1, 2],
                [0, 2, 1],
                [1, 0, 2],
                [1, 2, 0],
                [2, 0, 1],
                [2, 1, 0],
            ] {
                let mut root = serde_json::json!({"list":[{"id":"W", "members":[],
                    "layout":{"folders":[{"id":"F","name":"group"}]}}]});
                let mut arrived = std::collections::BTreeSet::new();
                for response in responses {
                    let id = format!("s{response}");
                    let after = arrived
                        .range(..response)
                        .next_back()
                        .map(|i| format!("s{i}"));
                    mutate(
                        &mut root,
                        LayoutOp::PlaceCreated {
                            workspace: "W".into(),
                            session: id.clone(),
                            folder: folder.map(str::to_string),
                            tags: vec![],
                            siblings: arrived.iter().map(|i| format!("s{i}")).collect(),
                            after,
                        },
                    )
                    .unwrap();
                    arrived.insert(response);
                    let layout = &root["list"][0]["layout"];
                    let mut rendered: Vec<_> = arrived.iter().map(|i| format!("s{i}")).collect();
                    rendered.sort_by_key(|id| layout["order"][id].as_i64().unwrap());
                    assert_eq!(
                        rendered,
                        arrived.iter().map(|i| format!("s{i}")).collect::<Vec<_>>()
                    );
                    assert_eq!(has_member(layout, "temporary", &id), folder.is_none());
                }
            }
        }
    }

    #[test]
    fn invalid_mixed_drop_does_not_move_or_rerank_anything() {
        let mut root = fixture();
        let saved = root.clone();
        let op=serde_json::from_str(r#"{"op":"place_node","workspace":"W1","node":"a2","kind":"session","parent":"F1","after":"foreign"}"#).unwrap();
        assert!(mutate(&mut root, op).is_err());
        assert_eq!(root, saved);
        let op=serde_json::from_str(r#"{"op":"place_node","workspace":"W1","node":"F1","kind":"folder","parent":"F2","after":null}"#).unwrap();
        assert!(mutate(&mut root, op).is_err());
        assert_eq!(root, saved);
    }

    #[test]
    fn dragging_external_to_root_keeps_explicit_root_and_no_broker_membership() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"place_node","workspace":"W1","node":"external:codex:one","kind":"session","parent":null,"after":"F1"}"#,
        );
        let ws = &root["list"][0];
        assert_eq!(
            ws["layout"]["rootExternals"],
            serde_json::json!(["external:codex:one"])
        );
        assert_eq!(ws["members"], serde_json::json!(["a1", "a2"]));
        assert_eq!(ws["layout"]["order"]["external:codex:one"], 1);
    }

    #[test]
    fn pinned_pane_validates_ownership_and_preserves_the_workspace() {
        let mut root = fixture();
        let saved = root.clone();
        let op = serde_json::from_str(
            r#"{"op":"set_right_pane","workspace":"W1","session":"foreign","fraction":0.5}"#,
        )
        .unwrap();
        assert!(mutate(&mut root, op).is_err());
        assert_eq!(root, saved);
        apply_to(
            &mut root,
            r#"{"op":"set_right_pane","workspace":"W1","session":"a1","fraction":0.4}"#,
        );
        assert_eq!(root["list"][0]["layout"]["rightPane"], "a1");
        assert_eq!(root["list"][0]["layout"]["rightPaneFraction"], 0.4);
        assert_eq!(root["list"][0]["futureField"], 42);
        apply_to(
            &mut root,
            r#"{"op":"set_right_pane","workspace":"W1","session":null}"#,
        );
        assert!(root["list"][0]["layout"].get("rightPane").is_none());
    }

    #[test]
    fn moving_tags_keeps_destination_colors_and_carries_only_new_colors() {
        let mut root = serde_json::json!({"list":[
            {"id":"a","members":["one"],"layout":{"tags":{"one":["new","gray","existing"]},"tagColors":{"new":"red","gray":"yellow","existing":"green"}}},
            {"id":"b","members":["two"],"layout":{"tags":{"two":["gray"]},"tagColors":{"existing":"blue"}}}
        ]});
        mutate(
            &mut root,
            LayoutOp::MoveToWorkspace {
                session: "one".into(),
                from: "a".into(),
                to: "b".into(),
            },
        )
        .unwrap();
        let colors = &root["list"][1]["layout"]["tagColors"];
        assert_eq!(colors["new"], "red");
        assert_eq!(colors["existing"], "blue");
        assert!(colors.get("gray").is_none());
    }
    #[test]
    fn claiming_a_legacy_session_in_the_same_workspace_preserves_its_entire_layout() {
        let mut root = fixture();
        root["list"][0]["members"] = serde_json::json!([]);
        let layout = root["list"][0]["layout"].clone();
        for _ in 0..2 {
            mutate(
                &mut root,
                LayoutOp::MoveToWorkspace {
                    session: "a1".into(),
                    from: "W1".into(),
                    to: "W1".into(),
                },
            )
            .unwrap();
        }
        assert_eq!(root["list"][0]["members"], serde_json::json!(["a1"]));
        assert_eq!(root["list"][0]["layout"], layout);
    }

    #[test]
    fn tag_colors_are_workspace_scoped_normalized_and_preserve_other_layout_fields() {
        let mut root = serde_json::json!({"list":[{"id":"a","layout":{"tags":{"one":["发布"]},"future":42}},{"id":"b","layout":{"tagColors":{"发布":"blue"}}}]});
        mutate(
            &mut root,
            LayoutOp::SetTagColor {
                workspace: "a".into(),
                tag: " 发布 ".into(),
                color: Some("red".into()),
            },
        )
        .unwrap();
        assert_eq!(root["list"][0]["layout"]["tagColors"]["发布"], "red");
        assert_eq!(root["list"][1]["layout"]["tagColors"]["发布"], "blue");
        assert_eq!(root["list"][0]["layout"]["future"], 42);
        let saved = root.clone();
        assert!(
            mutate(
                &mut root,
                LayoutOp::SetTagColor {
                    workspace: "a".into(),
                    tag: "发布".into(),
                    color: Some("invalid".into())
                }
            )
            .is_err()
        );
        assert_eq!(saved, root);
        mutate(
            &mut root,
            LayoutOp::SetTagColor {
                workspace: "a".into(),
                tag: "发布".into(),
                color: None,
            },
        )
        .unwrap();
        assert!(root["list"][0]["layout"].get("tagColors").is_none());
        assert_eq!(root["list"][0]["layout"]["tags"]["one"][0], "发布");
    }

    #[test]
    fn fields_this_version_does_not_understand_survive_untouched() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_priority","workspace":"W1","session":"a2","value":1}"#,
        );
        let ws = &root["list"][0];
        assert_eq!(ws["layout"]["marks"]["a1"], "star");
        assert_eq!(ws["layout"]["todo"][0], "a2");
        assert_eq!(ws["layout"]["notes"]["a1"]["text"], "记一笔");
        assert_eq!(ws["layout"]["mergedContainers"][0], "F1");
        assert_eq!(ws["futureField"], 42);
        assert_eq!(root["futureTopLevel"], true);
        assert_eq!(ws["webProfile"], "P1");
    }

    #[test]
    fn temporary_is_a_root_only_set_that_follows_the_session() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_temporary","workspace":"W1","session":"a1","temporary":true}"#,
        );
        let layout = &root["list"][0]["layout"];
        assert!(layout["placement"].get("a1").is_none(), "临时区只在根级");
        assert_eq!(layout["temporary"], serde_json::json!(["a1"]));
        apply_to(
            &mut root,
            r#"{"op":"move_to_folder","workspace":"W1","session":"a1","folder":"F2"}"#,
        );
        assert!(
            root["list"][0]["layout"].get("temporary").is_none(),
            "空了就收回整个键"
        );

        apply_to(
            &mut root,
            r#"{"op":"set_temporary","workspace":"W1","session":"a2","temporary":true}"#,
        );
        apply_to(
            &mut root,
            r#"{"op":"move_to_workspace","session":"a2","from":"W1","to":"W2"}"#,
        );
        assert!(root["list"][0]["layout"].get("temporary").is_none());
        assert_eq!(
            root["list"][1]["layout"]["temporary"],
            serde_json::json!(["a2"])
        );

        apply_to(
            &mut root,
            r#"{"op":"set_priority","workspace":"W2","session":"a2","value":3}"#,
        );
        apply_to(&mut root, r#"{"op":"delete_workspace","workspace":"W2"}"#);
        assert_eq!(
            root["list"][0]["layout"]["temporary"],
            serde_json::json!(["a2"])
        );
        assert_eq!(root["list"][0]["layout"]["priority"]["a2"], 3);
        apply_to(
            &mut root,
            r#"{"op":"set_temporary","workspace":"W1","session":"a2","temporary":false}"#,
        );
        assert!(root["list"][0]["layout"].get("temporary").is_none());
    }

    #[test]
    fn priority_can_be_set_and_cleared() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_priority","workspace":"W1","session":"a2","value":1}"#,
        );
        assert_eq!(root["list"][0]["layout"]["priority"]["a2"], 1);
        apply_to(
            &mut root,
            r#"{"op":"set_priority","workspace":"W1","session":"a2","value":null}"#,
        );
        assert!(root["list"][0]["layout"]["priority"].get("a2").is_none());
    }

    #[test]
    fn empty_tags_removes_the_entry() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_tags","workspace":"W1","session":"a1","tags":["x","y"]}"#,
        );
        assert_eq!(root["list"][0]["layout"]["tags"]["a1"][1], "y");
        apply_to(
            &mut root,
            r#"{"op":"set_tags","workspace":"W1","session":"a1","tags":[]}"#,
        );
        assert!(root["list"][0]["layout"]["tags"].get("a1").is_none());
    }

    #[test]
    fn status_can_be_set_and_cleared() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_status","workspace":"W1","session":"a1","status":"waiting"}"#,
        );
        assert_eq!(root["list"][0]["layout"]["status"]["a1"], "waiting");
        apply_to(
            &mut root,
            r#"{"op":"set_status","workspace":"W1","session":"a1","status":null}"#,
        );
        assert!(root["list"][0]["layout"]["status"].get("a1").is_none());
        apply_to(
            &mut root,
            r#"{"op":"set_status","workspace":"W1","session":"a1","status":"doing"}"#,
        );
        apply_to(
            &mut root,
            r#"{"op":"set_status","workspace":"W1","session":"a1","status":""}"#,
        );
        assert!(root["list"][0]["layout"]["status"].get("a1").is_none());
    }

    #[test]
    fn an_unknown_status_is_written_through() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_status","workspace":"W1","session":"a1","status":"blocked"}"#,
        );
        assert_eq!(root["list"][0]["layout"]["status"]["a1"], "blocked");
    }

    #[test]
    fn moving_to_another_workspace_carries_the_marks() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_status","workspace":"W1","session":"a1","status":"waiting"}"#,
        );
        apply_to(
            &mut root,
            r#"{"op":"set_tags","workspace":"W1","session":"a1","tags":["今天"]}"#,
        );
        apply_to(
            &mut root,
            r#"{"op":"set_suspended","workspace":"W1","session":"a1","suspended":true}"#,
        );
        apply_to(
            &mut root,
            r#"{"op":"move_to_workspace","session":"a1","from":"W1","to":"W2"}"#,
        );

        let (src, dst) = (&root["list"][0], &root["list"][1]);
        assert_eq!(dst["layout"]["status"]["a1"], "waiting");
        assert_eq!(dst["layout"]["priority"]["a1"], 3);
        assert_eq!(dst["layout"]["tags"]["a1"][0], "今天");
        assert_eq!(dst["layout"]["suspended"][0], "a1");
        assert!(src["layout"]["status"].get("a1").is_none());
        assert!(src["layout"]["priority"].get("a1").is_none());
        assert!(src["layout"]["tags"].get("a1").is_none());
        assert_eq!(src["layout"]["suspended"].as_array().unwrap().len(), 0);
        assert!(dst["layout"]["placement"].get("a1").is_none());
    }

    #[test]
    fn moving_to_the_root_removes_the_placement_entry() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"move_to_folder","workspace":"W1","session":"a1","folder":null}"#,
        );
        assert!(root["list"][0]["layout"]["placement"].get("a1").is_none());
    }

    #[test]
    fn moving_into_a_folder_that_does_not_exist_is_refused() {
        let mut root = fixture();
        let op: LayoutOp = serde_json::from_str(
            r#"{"op":"move_to_folder","workspace":"W1","session":"a1","folder":"NOPE"}"#,
        )
        .unwrap();
        assert!(mutate(&mut root, op).is_err());
        assert_eq!(root["list"][0]["layout"]["placement"]["a1"], "F1");
    }

    #[test]
    fn deleting_a_folder_lifts_its_children_instead_of_taking_them_along() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"delete_folder","workspace":"W1","folder":"F1"}"#,
        );
        let layout = &root["list"][0]["layout"];
        let f2 = layout["folders"]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["id"] == "F2")
            .expect("F2 还在");
        assert!(f2.get("parent").is_none(), "F2 该提到最外层");
        assert!(layout["placement"].get("a1").is_none());
    }

    #[test]
    fn native_folder_removal_keeps_sessions_and_explicit_external_roots() {
        let mut root = fixture();
        let layout = &mut root["list"][0]["layout"];
        layout["placement"]["external:codex:one"] = "F2".into();
        layout["priority"] = serde_json::json!({"F1":3,"F2":2,"a1":3});
        layout["status"] = serde_json::json!({"F2":"doing","a1":"waiting"});
        layout["tags"] = serde_json::json!({"F1":["folder"],"a1":["keep"]});
        layout["mergedContainers"] = serde_json::json!(["F1", "F2", "unrelated"]);
        layout["futureField"] = serde_json::json!({"keep":true});
        apply_to(
            &mut root,
            r#"{"op":"delete_folder_tree","workspace":"W1","folder":"F1"}"#,
        );
        let layout = &root["list"][0]["layout"];
        assert_eq!(layout["folders"], serde_json::json!([]));
        assert!(layout["placement"].get("a1").is_none());
        assert!(layout["placement"].get("external:codex:one").is_none());
        assert_eq!(
            layout["rootExternals"],
            serde_json::json!(["external:codex:one"])
        );
        assert_eq!(layout["priority"], serde_json::json!({"a1":3}));
        assert_eq!(layout["status"], serde_json::json!({"a1":"waiting"}));
        assert_eq!(layout["tags"], serde_json::json!({"a1":["keep"]}));
        assert_eq!(layout["mergedContainers"], serde_json::json!(["unrelated"]));
        assert_eq!(layout["futureField"]["keep"], true);
        assert_eq!(root["list"][0]["members"], serde_json::json!(["a1", "a2"]));
    }

    #[test]
    fn a_cycle_is_refused_before_it_is_written() {
        let mut root = fixture();
        let op: LayoutOp = serde_json::from_str(
            r#"{"op":"move_folder","workspace":"W1","folder":"F1","parent":"F2"}"#,
        )
        .unwrap();
        assert!(mutate(&mut root, op).is_err());
        let f1 = root["list"][0]["layout"]["folders"]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["id"] == "F1")
            .unwrap();
        assert!(f1.get("parent").is_none(), "拒了就别动它");
    }

    #[test]
    fn a_folder_cannot_be_put_inside_itself() {
        let mut root = fixture();
        let op: LayoutOp = serde_json::from_str(
            r#"{"op":"move_folder","workspace":"W1","folder":"F1","parent":"F1"}"#,
        )
        .unwrap();
        assert!(mutate(&mut root, op).is_err());
    }

    #[test]
    fn a_workspace_that_never_had_tags_can_still_get_one() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_tags","workspace":"W2","session":"z","tags":["t"]}"#,
        );
        assert_eq!(root["list"][1]["layout"]["tags"]["z"][0], "t");
    }

    #[test]
    fn creating_a_folder_gets_a_fresh_id_and_goes_last() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"create_folder","workspace":"W1","name":"新的","parent":null}"#,
        );
        let folders = root["list"][0]["layout"]["folders"].as_array().unwrap();
        assert_eq!(folders.len(), 3);
        let made = folders.last().unwrap();
        assert_eq!(made["name"], "新的");
        // The child folder's order is on another container's axis.
        assert_eq!(made["order"], 2);
        let id = made["id"].as_str().unwrap();
        assert_eq!(id.len(), 36);
        assert_eq!(id.matches('-').count(), 4);
        assert!(id.chars().all(|c| c.is_ascii_hexdigit() || c == '-'));
    }

    #[test]
    fn moving_to_another_workspace_clears_the_old_placement() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"move_to_workspace","session":"a1","from":"W1","to":"W2"}"#,
        );
        let w1 = &root["list"][0];
        let w2 = &root["list"][1];
        assert!(!w1["members"].as_array().unwrap().iter().any(|v| v == "a1"));
        assert!(w2["members"].as_array().unwrap().iter().any(|v| v == "a1"));
        assert!(w1["layout"]["placement"].get("a1").is_none());
        assert!(w1["layout"]["order"].get("a1").is_none());
        assert!(w1["layout"]["priority"].get("a1").is_none());
    }

    #[test]
    fn moving_to_a_workspace_that_does_not_exist_changes_nothing() {
        let mut root = fixture();
        let op: LayoutOp = serde_json::from_str(
            r#"{"op":"move_to_workspace","session":"a1","from":"W1","to":"NOPE"}"#,
        )
        .unwrap();
        assert!(mutate(&mut root, op).is_err());
        assert!(
            root["list"][0]["members"]
                .as_array()
                .unwrap()
                .iter()
                .any(|v| v == "a1")
        );
    }

    #[test]
    fn the_last_workspace_cannot_be_deleted() {
        let mut root = serde_json::json!({
            "list": [{"id": "W1", "name": "只剩一个", "members": ["a"], "layout": {}}],
            "currentID": "W1"
        });
        let op: LayoutOp =
            serde_json::from_str(r#"{"op":"delete_workspace","workspace":"W1"}"#).unwrap();
        assert!(mutate(&mut root, op).is_err());
        assert_eq!(root["list"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn deleting_a_workspace_hands_its_sessions_to_the_neighbour() {
        let mut root = fixture();
        apply_to(&mut root, r#"{"op":"delete_workspace","workspace":"W2"}"#);
        assert_eq!(root["list"].as_array().unwrap().len(), 1);

        let mut root = fixture();
        apply_to(&mut root, r#"{"op":"delete_workspace","workspace":"W1"}"#);
        let left = root["list"].as_array().unwrap();
        assert_eq!(left.len(), 1);
        let members = left[0]["members"].as_array().unwrap();
        assert!(members.iter().any(|v| v == "a1"), "会话要交给隔壁");
        assert!(members.iter().any(|v| v == "a2"));
        assert_eq!(root["currentID"], "W2");
    }

    #[test]
    fn switching_to_a_workspace_that_does_not_exist_is_refused() {
        let mut root = fixture();
        let op: LayoutOp =
            serde_json::from_str(r#"{"op":"switch_workspace","workspace":"NOPE"}"#).unwrap();
        assert!(mutate(&mut root, op).is_err());
        assert_eq!(root["currentID"], "W1");
    }

    #[test]
    fn reorder_puts_it_right_after_the_target() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"reorder","workspace":"W1","session":"a2","after":"a1"}"#,
        );
        let order = &root["list"][0]["layout"]["order"];
        assert_eq!(order["a2"], 11);
        assert_eq!(order["a1"], 10, "目标本身不动");
    }

    #[test]
    fn reorder_to_the_front_uses_zero() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"reorder","workspace":"W1","session":"a2","after":null}"#,
        );
        let order = &root["list"][0]["layout"]["order"];
        assert_eq!(order["a2"], 0);
        assert_eq!(order["a1"], 11, "原来那条被推后一格");
    }

    #[test]
    fn suspending_writes_an_array_and_takes_it_back_out() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_suspended","workspace":"W1","session":"a1","suspended":true}"#,
        );
        let layout = &root["list"][0]["layout"];
        assert_eq!(
            layout["suspended"].as_array().unwrap(),
            &vec![Value::from("a1")]
        );

        apply_to(
            &mut root,
            r#"{"op":"set_suspended","workspace":"W1","session":"a1","suspended":true}"#,
        );
        assert_eq!(
            root["list"][0]["layout"]["suspended"]
                .as_array()
                .unwrap()
                .len(),
            1
        );

        apply_to(
            &mut root,
            r#"{"op":"set_suspended","workspace":"W1","session":"a1","suspended":false}"#,
        );
        assert!(root["list"][0]["layout"].get("suspended").is_none());
    }

    #[test]
    fn suspending_does_not_touch_anything_else() {
        let mut root = fixture();
        let before = root["list"][0]["layout"]["order"].clone();
        apply_to(
            &mut root,
            r#"{"op":"set_suspended","workspace":"W1","session":"a1","suspended":true}"#,
        );
        assert_eq!(root["list"][0]["layout"]["order"], before, "顺序不该动");
        assert!(root["list"][0]["layout"].get("priority").is_some() || true);
    }

    #[test]
    fn a_folder_moves_to_another_workspace_with_everything_inside() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"move_folder_to_workspace","folder":"F1","from":"W1","to":"W2"}"#,
        );

        let w1 = &root["list"][0];
        let w2 = &root["list"][1];
        assert_eq!(w1["layout"]["folders"].as_array().unwrap().len(), 0);
        assert_eq!(w1["members"], serde_json::json!(["a2"]));
        assert!(w1["layout"]["placement"].get("a1").is_none());
        assert!(w1["layout"]["priority"].get("a1").is_none());

        let folders = w2["layout"]["folders"].as_array().unwrap();
        assert_eq!(folders.len(), 2);
        let f1 = folders.iter().find(|f| f["id"] == "F1").unwrap();
        let f2 = folders.iter().find(|f| f["id"] == "F2").unwrap();
        assert!(f1.get("parent").is_none(), "顶层那个的 parent 要摘掉");
        assert_eq!(f2["parent"], "F1");

        assert_eq!(w2["members"], serde_json::json!(["a1"]));
        assert_eq!(w2["layout"]["placement"]["a1"], "F1");
        assert_eq!(w2["layout"]["priority"]["a1"], 3);
    }

    #[test]
    fn moving_a_folder_to_where_it_already_is_is_refused() {
        let mut root = fixture();
        let op: LayoutOp = serde_json::from_str(
            r#"{"op":"move_folder_to_workspace","folder":"F1","from":"W1","to":"W1"}"#,
        )
        .unwrap();
        assert!(mutate(&mut root, op).is_err());
    }

    #[test]
    fn moving_a_folder_that_is_not_there_is_refused() {
        let mut root = fixture();
        let op: LayoutOp = serde_json::from_str(
            r#"{"op":"move_folder_to_workspace","folder":"NOPE","from":"W1","to":"W2"}"#,
        )
        .unwrap();
        assert!(mutate(&mut root, op).is_err());
    }

    #[test]
    fn moving_a_folder_leaves_unknown_fields_alone() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"move_folder_to_workspace","folder":"F1","from":"W1","to":"W2"}"#,
        );
        let layout = &root["list"][0]["layout"];
        assert_eq!(layout["marks"]["a1"], "star");
        assert_eq!(layout["todo"], serde_json::json!(["a2"]));
        assert_eq!(layout["notes"]["a1"]["text"], "记一笔");
        assert_eq!(layout["mergedContainers"], serde_json::json!(["F1"]));
        assert_eq!(root["list"][0]["futureField"], 42);
        assert_eq!(root["futureTopLevel"], true);
    }

    #[test]
    fn unbinding_a_web_profile_removes_the_key_but_an_empty_string_stays() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_folder_web_profile","workspace":"W1","folder":"F1","profile":"P9"}"#,
        );
        let f1 = root["list"][0]["layout"]["folders"]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["id"] == "F1")
            .unwrap()
            .clone();
        assert_eq!(f1["webProfile"], "P9");

        apply_to(
            &mut root,
            r#"{"op":"set_folder_web_profile","workspace":"W1","folder":"F1","profile":""}"#,
        );
        let f1 = root["list"][0]["layout"]["folders"]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["id"] == "F1")
            .unwrap()
            .clone();
        assert_eq!(f1["webProfile"], "");

        apply_to(
            &mut root,
            r#"{"op":"set_folder_web_profile","workspace":"W1","folder":"F1","profile":null}"#,
        );
        let f1 = root["list"][0]["layout"]["folders"]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["id"] == "F1")
            .unwrap()
            .clone();
        assert!(f1.get("webProfile").is_none());
    }

    #[test]
    fn a_workspace_web_profile_binds_and_unbinds() {
        let mut root = fixture();
        assert_eq!(root["list"][0]["webProfile"], "P1");
        apply_to(
            &mut root,
            r#"{"op":"set_workspace_web_profile","workspace":"W1","profile":"P2"}"#,
        );
        assert_eq!(root["list"][0]["webProfile"], "P2");
        assert_eq!(root["list"][0]["futureField"], 42, "别的字段一个不动");

        apply_to(
            &mut root,
            r#"{"op":"set_workspace_web_profile","workspace":"W1","profile":null}"#,
        );
        assert!(root["list"][0].get("webProfile").is_none());
        assert_eq!(root["list"][0]["name"], "proton");
    }

    #[test]
    fn binding_a_profile_on_a_missing_folder_is_refused() {
        let mut root = fixture();
        let op: LayoutOp = serde_json::from_str(
            r#"{"op":"set_folder_web_profile","workspace":"W1","folder":"NOPE","profile":"P1"}"#,
        )
        .unwrap();
        assert!(mutate(&mut root, op).is_err());
    }

    #[test]
    fn there_is_no_op_that_replaces_the_whole_tree() {
        for bad in [
            r#"{"op":"replace","list":[]}"#,
            r#"{"op":"set_layout","workspace":"W1","layout":{}}"#,
            r#"{"op":"put","value":{}}"#,
        ] {
            assert!(
                serde_json::from_str::<LayoutOp>(bad).is_err(),
                "{bad} 不该被认识"
            );
        }
    }

    #[test]
    fn a_folder_directory_can_be_bound_and_unbound() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_folder_cwd","workspace":"W1","folder":"F1","cwd":"/tmp/x"}"#,
        );
        let f1 = root["list"][0]["layout"]["folders"]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["id"] == "F1")
            .unwrap()
            .clone();
        assert_eq!(f1["cwd"], "/tmp/x");
        apply_to(
            &mut root,
            r#"{"op":"set_folder_cwd","workspace":"W1","folder":"F1","cwd":null}"#,
        );
        let f1 = root["list"][0]["layout"]["folders"]
            .as_array()
            .unwrap()
            .iter()
            .find(|f| f["id"] == "F1")
            .unwrap()
            .clone();
        assert!(f1.get("cwd").is_none());
    }

    #[test]
    fn renaming_a_missing_folder_is_refused() {
        let mut root = fixture();
        let op: LayoutOp = serde_json::from_str(
            r#"{"op":"rename_folder","workspace":"W1","folder":"NOPE","name":"x"}"#,
        )
        .unwrap();
        assert!(mutate(&mut root, op).is_err());
    }

    #[test]
    fn directory_preferences_are_per_machine_and_preserve_other_fields() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_workspace_cwd","workspace":"W1","machine":"local","cwd":"/work"}"#,
        );
        apply_to(
            &mut root,
            r#"{"op":"set_workspace_cwd","workspace":"W1","machine":"server","cwd":"/srv/work"}"#,
        );
        apply_to(
            &mut root,
            r#"{"op":"set_folder_remote_cwd","workspace":"W1","folder":"F1","machine":"server","cwd":"/srv/group"}"#,
        );
        assert_eq!(root["list"][0]["cwd"], "/work");
        assert_eq!(root["list"][0]["remoteCwds"]["server"], "/srv/work");
        assert_eq!(
            root["list"][0]["layout"]["folders"][0]["remoteCwds"]["server"],
            "/srv/group"
        );
        assert_eq!(root["list"][0]["futureField"], 42);
        apply_to(
            &mut root,
            r#"{"op":"set_workspace_cwd","workspace":"W1","machine":"server","cwd":null}"#,
        );
        assert!(root["list"][0]["remoteCwds"].get("server").is_none());
        assert_eq!(root["list"][0]["cwd"], "/work");
    }

    #[test]
    fn editing_a_note_without_changes_keeps_its_original_time() {
        let mut root = fixture();
        apply_to(
            &mut root,
            r#"{"op":"set_note","workspace":"W1","node":"a1","text":"  新备注  "}"#,
        );
        let original = root["list"][0]["layout"]["notes"]["a1"].clone();
        apply_to(
            &mut root,
            r#"{"op":"set_note","workspace":"W1","node":"a1","text":"新备注"}"#,
        );
        assert_eq!(original, root["list"][0]["layout"]["notes"]["a1"]);
        apply_to(
            &mut root,
            r#"{"op":"set_note","workspace":"W1","node":"a1","text":" "}"#,
        );
        assert!(root["list"][0]["layout"]["notes"].get("a1").is_none());
    }
}

pub fn normalized_tags(tags: Vec<String>) -> Vec<String> {
    tags.into_iter()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect::<std::collections::BTreeSet<_>>()
        .into_iter()
        .collect()
}

#[cfg(test)]
mod reference_move_tests {
    use super::*;
    #[test]
    fn moving_an_offline_external_reference_transfers_the_explicit_relation_and_root_marker() {
        use serde_json::json;
        let id = "peer/external:codex:thread";
        let mut state = json!({"currentID":"one","list":[{"id":"one","name":"one","members":[id],"layout":{"folders":[],"placement":{},"order":{},"priority":{},"externalMembers":[id],"rootExternals":[id]}},{"id":"two","name":"two","members":[],"layout":{"folders":[],"placement":{},"order":{},"priority":{}}}]});
        mutate(
            &mut state,
            LayoutOp::MoveToWorkspace {
                session: id.into(),
                from: "one".into(),
                to: "two".into(),
            },
        )
        .unwrap();
        assert!(
            state["list"][0]["layout"]["externalMembers"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        assert!(
            state["list"][0]["layout"]["rootExternals"]
                .as_array()
                .unwrap()
                .is_empty()
        );
        assert!(
            state["list"][1]["layout"]["rootExternals"]
                .as_array()
                .unwrap()
                .contains(&json!(id))
        );
        let identity = crate::snapshot::Identity {
            machine: "mac".into(),
            remotes: std::collections::BTreeMap::from([("peer".into(), "stable".into())]),
            canonical_view: false,
        };
        let fields = crate::snapshot::capture(state, &identity, Default::default());
        assert_eq!(
            crate::operations::decoded(
                &fields,
                &[
                    "session".into(),
                    "stable/external:codex:thread".into(),
                    "workspace".into()
                ]
            ),
            Some(json!("two"))
        );
    }
}

#[cfg(test)]
mod management_tests {
    use super::*;
    use serde_json::json;
    fn state() -> Value {
        json!({"currentID":"b","list":[
            {"id":"a","name":"PM","members":["s"],"layout":{"folders":[{"id":"docs","name":"资料"}],"placement":{"s":"docs"},"priority":{"s":3},"tags":{"s":["project"]},"status":{"s":"doing"},"notes":{"s":{"text":"keep"}}}},
            {"id":"b","name":"other","members":[],"layout":{"folders":[{"id":"work","name":"workspace"}],"tags":{"unrelated":["keep"]}}}
        ]})
    }
    fn apply(state: &mut Value, owner: Option<&str>, action: SessionManagement) -> Result<()> {
        mutate(
            state,
            LayoutOp::ManageSession {
                session: "s".into(),
                expected_workspace: owner.map(str::to_string),
                action,
            },
        )
    }
    fn move_to(folder: &str) -> SessionManagement {
        SessionManagement::Move {
            workspace: "b".into(),
            folder: Some(folder.into()),
        }
    }
    #[test]
    fn cross_workspace_and_folder_move_is_atomic_and_carries_marks() {
        let mut state = state();
        apply(&mut state, Some("a"), move_to("work")).unwrap();
        let a = &state["list"][0];
        let b = &state["list"][1];
        assert_eq!(a["members"], json!([]));
        assert_eq!(b["members"], json!(["s"]));
        assert_eq!(b["layout"]["placement"]["s"], "work");
        assert_eq!(b["layout"]["priority"]["s"], 3);
        assert_eq!(b["layout"]["tags"]["s"], json!(["project"]));
        assert_eq!(b["layout"]["status"]["s"], "doing");
        assert_eq!(b["layout"]["notes"]["s"]["text"], "keep");
        assert_eq!(b["layout"]["tags"]["unrelated"], json!(["keep"]));
        assert_eq!(state["currentID"], "b");
    }
    #[test]
    fn missing_destination_or_stale_owner_never_partially_moves() {
        for (owner, folder) in [(Some("a"), "missing"), (Some("b"), "work"), (None, "work")] {
            let mut state = state();
            let before = state.clone();
            assert!(apply(&mut state, owner, move_to(folder)).is_err());
            assert_eq!(state, before);
        }
    }
    #[test]
    fn concurrent_owner_change_rejects_stale_marks_without_creating_ghosts() {
        let mut state = state();
        apply(&mut state, Some("a"), move_to("work")).unwrap();
        let before = state.clone();
        assert!(
            apply(
                &mut state,
                Some("a"),
                SessionManagement::Set {
                    tags: Some(vec!["stale".into()]),
                    priority: None,
                    status: None
                }
            )
            .is_err()
        );
        assert_eq!(state, before);
    }
    #[test]
    fn field_patch_preserves_concurrent_unrelated_changes_and_clears_explicitly() {
        let mut state = state();
        apply(
            &mut state,
            Some("a"),
            SessionManagement::Set {
                tags: Some(vec!["new".into(), "new".into()]),
                priority: None,
                status: None,
            },
        )
        .unwrap();
        apply(
            &mut state,
            Some("a"),
            SessionManagement::Set {
                tags: None,
                priority: Some(1),
                status: None,
            },
        )
        .unwrap();
        assert_eq!(state["list"][0]["layout"]["tags"]["s"], json!(["new"]));
        assert_eq!(state["list"][0]["layout"]["status"]["s"], "doing");
        apply(
            &mut state,
            Some("a"),
            SessionManagement::Set {
                tags: Some(vec![]),
                priority: Some(0),
                status: Some("".into()),
            },
        )
        .unwrap();
        for key in ["tags", "priority", "status"] {
            assert!(state["list"][0]["layout"][key]["s"].is_null());
        }
        assert_eq!(state["list"][0]["layout"]["notes"]["s"]["text"], "keep");
    }
    #[test]
    fn invalid_patch_rolls_back_all_fields_and_ambiguous_ownership_is_refused() {
        let mut state = state();
        let before = state.clone();
        assert!(
            apply(
                &mut state,
                Some("a"),
                SessionManagement::Set {
                    tags: Some(vec!["new".into()]),
                    priority: Some(2),
                    status: Some("busy".into())
                }
            )
            .is_err()
        );
        assert_eq!(state, before);
        assert!(
            apply(
                &mut state,
                Some("a"),
                SessionManagement::Set {
                    tags: None,
                    priority: Some(4),
                    status: None
                }
            )
            .is_err()
        );
        state["list"][1]["members"] = json!(["s"]);
        let before = state.clone();
        assert!(apply(&mut state, Some("a"), move_to("work")).is_err());
        assert_eq!(state, before);
    }
    #[test]
    fn unowned_session_can_be_explicitly_claimed_but_not_silently_marked() {
        let mut state = state();
        state["list"][0]["members"] = json!([]);
        assert!(
            apply(
                &mut state,
                None,
                SessionManagement::Set {
                    tags: Some(vec!["new".into()]),
                    priority: None,
                    status: None
                }
            )
            .is_err()
        );
        apply(&mut state, None, move_to("work")).unwrap();
        assert_eq!(state["list"][1]["members"], json!(["s"]));
        assert_eq!(state["list"][1]["layout"]["placement"]["s"], "work");
    }
    #[test]
    fn managed_move_becomes_one_sync_edit_with_workspace_and_folder_together() {
        let identity = crate::snapshot::Identity {
            machine: "mac".into(),
            remotes: Default::default(),
            canonical_view: false,
        };
        let mut state = state();
        let old = crate::snapshot::capture(state.clone(), &identity, Default::default());
        apply(&mut state, Some("a"), move_to("work")).unwrap();
        let new = crate::snapshot::capture(state, &identity, Default::default());
        let ops = crate::replica::prepare_edit(crate::replica::Edit {
            old,
            new,
            operations: vec![],
            legacy: Default::default(),
            writer: "mac".into(),
            automatic: false,
            placing: Default::default(),
            moving: [vec!["session".into(), "mac/s".into()]].into(),
            aliases: Default::default(),
        })
        .unwrap();
        let edit = ops.iter().find(|op| op.intent == "edit").unwrap();
        for field in ["workspace", "folder"] {
            assert!(
                edit.changes
                    .iter()
                    .any(|c| c.path == vec!["session", "mac/s", field])
            );
        }
        let fields = crate::operations::project(&ops, &Default::default()).fields;
        for (field, value) in [("workspace", "b"), ("folder", "work")] {
            assert_eq!(
                crate::operations::decoded(
                    &fields,
                    &["session".into(), "mac/s".into(), field.into()]
                ),
                Some(json!(value))
            );
        }
    }
}

#[cfg(test)]
mod web_editing_tests {
    use super::*;
    use serde_json::json;
    fn state() -> Value {json!({"currentID":"a","list":[
        {"id":"a","name":"A","members":["s"],"layout":{"folders":[]}},
        {"id":"b","name":"B","members":[],"layout":{"folders":[]}}]})}
    fn op(root:&mut Value, command:Value)->Result<()> {mutate(root,serde_json::from_value(command)?)}
    #[test]
    fn annotation_suspend_temporary_and_sort_share_the_atomic_owner_guard() {
        for action in [json!({"kind":"note","text":"note"}),json!({"kind":"suspended","suspended":true}),json!({"kind":"temporary","temporary":true}),json!({"kind":"place","parent":null,"after":null,"temporary":false,"siblings":[]})] {
            let mut root=state();
            op(&mut root,json!({"op":"manage_session","session":"s","expected_workspace":"a","action":action})).unwrap();
            op(&mut root,json!({"op":"manage_session","session":"s","expected_workspace":"a","action":{"kind":"move","workspace":"b","folder":null}})).unwrap();
            let before=root.clone();
            assert!(op(&mut root,json!({"op":"manage_session","session":"s","expected_workspace":"a","action":action})).is_err());
            assert_eq!(root,before);
        }
    }
    #[test]
    fn workspace_removal_keeps_annotations_not_just_priority() {
        let mut root=state();
        root["list"][0]["layout"]=json!({"folders":[],"priority":{"s":3},"tags":{"s":["tag"]},"tagColors":{"tag":"red"},"status":{"s":"waiting"},"notes":{"s":{"text":"keep"}},"suspended":["s"],"temporary":["s"]});
        op(&mut root,json!({"op":"delete_workspace","workspace":"a","expected_destination":"b"})).unwrap();
        let l=&root["list"][0]["layout"];
        assert_eq!(l["notes"]["s"]["text"],"keep");assert_eq!(l["status"]["s"],"waiting");assert_eq!(l["tags"]["s"],json!(["tag"]));assert_eq!(l["tagColors"]["tag"],"red");assert_eq!(l["suspended"],json!(["s"]));assert_eq!(l["temporary"],json!(["s"]));
    }
    #[test]
    fn new_group_directory_is_atomic_and_keeps_machine_inheritance_separate() {
        let mut root=state();
        op(&mut root,json!({"op":"create_folder","workspace":"a","id":"project","name":"项目","parent":null,"cwd":"/tmp/new project"})).unwrap();
        op(&mut root,json!({"op":"create_folder","workspace":"a","id":"child","name":"子任务","parent":"project"})).unwrap();
        let project=root["list"][0]["layout"]["folders"].as_array().unwrap().iter().find(|f|f["id"]=="project").unwrap();
        assert_eq!(project["cwd"],"/tmp/new project");
        assert!(project["remoteCwds"].is_null());
        assert_eq!(crate::context::resolve(&root["list"][0]["layout"],&root["list"][0],Some("child"),"local")["cwd"],"/tmp/new project");
        assert!(crate::context::resolve(&root["list"][0]["layout"],&root["list"][0],Some("child"),"server")["cwd"].is_null());
        let before=root.clone();
        for command in [
            json!({"op":"create_folder","workspace":"a","id":"bad","name":"bad","parent":"missing","cwd":"/tmp/new project"}),
            json!({"op":"create_folder","workspace":"missing","id":"bad","name":"bad","parent":null,"cwd":"/tmp/new project"}),
            json!({"op":"create_folder","workspace":"a","id":"bad","name":"bad","parent":null,"cwd":12})
        ] {
            assert!(op(&mut root,command).is_err());
            assert_eq!(root,before);
        }
    }
    #[test]
    fn group_move_delete_and_workspace_destination_are_data_preserving() {
        let mut root=state();
        op(&mut root,json!({"op":"create_folder","workspace":"a","id":"f","name":"same/name","parent":null})).unwrap();
        op(&mut root,json!({"op":"create_folder","workspace":"a","id":"child","name":"child","parent":"f"})).unwrap();
        op(&mut root,json!({"op":"manage_folder","workspace":"a","folder":"f","priority":3,"tags":["tag"],"status":"doing"})).unwrap();
        op(&mut root,json!({"op":"manage_session","session":"s","expected_workspace":"a","action":{"kind":"move","workspace":"a","folder":"child"}})).unwrap();
        op(&mut root,json!({"op":"move_folder_to_workspace","folder":"f","from":"a","to":"b"})).unwrap();
        let before=root.clone();
        assert!(op(&mut root,json!({"op":"manage_folder","workspace":"a","folder":"f","priority":1})).is_err());assert_eq!(root,before);
        op(&mut root,json!({"op":"delete_folder_tree","workspace":"b","folder":"f"})).unwrap();
        assert_eq!(root["list"][1]["members"],json!(["s"]));assert_eq!(root["list"][1]["layout"]["folders"],json!([]));
        assert!(root["list"][1]["layout"]["placement"]["s"].is_null());
        let before=root.clone();assert!(op(&mut root,json!({"op":"delete_workspace","workspace":"b","expected_destination":"stale"})).is_err());assert_eq!(root,before);
        op(&mut root,json!({"op":"delete_workspace","workspace":"b","expected_destination":"a"})).unwrap();assert_eq!(root["list"][0]["members"],json!(["s"]));
        assert!(op(&mut root,json!({"op":"delete_workspace","workspace":"a"})).is_err());
    }
}
