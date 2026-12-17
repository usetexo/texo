//!
//!
//!
//!
//!
//!
//!
//!

use std::collections::{BTreeMap, BTreeSet, HashSet};

use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use texo_proto::broker::RuntimeSource;
use texo_proto::model::{Liveness, Session, SessionKind, SessionState};

use crate::session_rows::{self, LayoutView, MachineSessions, Row, ServeLayout, View};

pub const CACHE_VERSION: u64 = 1;

#[derive(Default)]
struct Machine {
    active: BTreeMap<String, Session>,
    archived: BTreeSet<String>,
    offline: bool,
    core_build: Option<String>,
    runtime_source: Option<RuntimeSource>,
}

impl Machine {
    fn upsert(&mut self, session: Session) -> (bool, bool) {
        let id = session.id.to_string();
        if session.archived {
            let was_active = self.active.remove(&id).is_some();
            let newly = self.archived.insert(id);
            return (was_active || newly, newly);
        }
        let was_archived = self.archived.remove(&id);
        let same = self.active.get(&id) == Some(&session);
        self.active.insert(id, session);
        (was_archived || !same, was_archived)
    }

    fn remove(&mut self, id: &str) -> (bool, bool) {
        let a = self.active.remove(id).is_some();
        let b = self.archived.remove(id);
        (a || b, b)
    }
}

///
fn snapshot(mut session: Session) -> Session {
    session.state = SessionState::Idle;
    session.liveness = Liveness::Restorable;
    match &mut session.kind {
        SessionKind::Terminal { env, .. } | SessionKind::AgentStream { env, .. } => env.clear(),
        _ => {}
    }
    session.snapshot = None;
    session.touched.clear();
    session.touched_thread = None;
    session.touched_after = None;
    session.host_build = None;
    session.creation = None;
    texo_proto::program_status::retain_results(&mut session.program_records);
    session.progress = None;
    session
}

///
fn split(sessions: Vec<Value>) -> (Vec<Session>, BTreeSet<String>, usize) {
    let mut active = Vec::new();
    let mut archived = BTreeSet::new();
    let mut skipped = 0;
    for value in sessions {
        if value.get("archived") == Some(&Value::Bool(true)) {
            match value.get("id").and_then(Value::as_str) {
                Some(id) => {
                    archived.insert(id.to_string());
                }
                None => skipped += 1,
            }
            continue;
        }
        match serde_json::from_value::<Session>(value) {
            Ok(session) => active.push(session),
            Err(_) => skipped += 1,
        }
    }
    (active, archived, skipped)
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct ResetSummary {
    pub active: usize,
    pub archived: usize,
    pub skipped: usize,
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Applied {
    pub event: Option<String>,
    pub changed: bool,
    pub layout_changed: bool,
    pub skipped: bool,
    pub archived_changed: bool,
}

#[derive(Default)]
pub struct SessionDirectory {
    machines: BTreeMap<String, Machine>,
    serve_layout: Option<ServeLayout>,
}

impl SessionDirectory {
    pub fn new() -> Self {
        Self::default()
    }

    ///
    pub fn reset(
        &mut self,
        machine: &str,
        sessions: Vec<Session>,
        archived: Option<BTreeSet<String>>,
        core_build: Option<String>,
        runtime_source: Option<RuntimeSource>,
    ) -> ResetSummary {
        let mut ids = BTreeSet::new();
        let mut active = Vec::new();
        for session in sessions {
            if session.archived {
                ids.insert(session.id.to_string());
            } else {
                active.push(session);
            }
        }
        ids.extend(archived.into_iter().flatten());
        self.replace(machine, active, ids, core_build, runtime_source)
    }

    fn replace(
        &mut self,
        machine: &str,
        active: Vec<Session>,
        archived: BTreeSet<String>,
        core_build: Option<String>,
        runtime_source: Option<RuntimeSource>,
    ) -> ResetSummary {
        let entry = self.machines.entry(machine.to_string()).or_default();
        entry.active = active.into_iter().map(|s| (s.id.to_string(), s)).collect();
        for id in &archived {
            entry.active.remove(id);
        }
        entry.archived = archived;
        entry.offline = false;
        if core_build.is_some() {
            entry.core_build = core_build;
        }
        if runtime_source.is_some() {
            entry.runtime_source = runtime_source;
        }
        ResetSummary { active: entry.active.len(), archived: entry.archived.len(), skipped: 0 }
    }

    ///
    pub fn apply(&mut self, machine: &str, event: &Value) -> Applied {
        let parsed;
        let event = match event {
            Value::String(line) => match serde_json::from_str::<Value>(line) {
                Ok(value) => {
                    parsed = value;
                    &parsed
                }
                Err(_) => return Applied::default(),
            },
            other => other,
        };
        let Some(name) = event.get("event").and_then(Value::as_str) else {
            return Applied::default();
        };
        let mut out = Applied { event: Some(name.to_string()), ..Applied::default() };
        match name {
            "session_added" | "session_changed" => {
                let raw = event.get("session").cloned().unwrap_or(Value::Null);
                let entry = self.machines.entry(machine.to_string()).or_default();
                match serde_json::from_value::<Session>(raw.clone()) {
                    Ok(session) => (out.changed, out.archived_changed) = entry.upsert(session),
                    Err(_) => {
                        out.skipped = true;
                        if raw.get("archived") == Some(&Value::Bool(true))
                            && let Some(id) = raw.get("id").and_then(Value::as_str)
                        {
                            let was_active = entry.active.remove(id).is_some();
                            out.archived_changed = entry.archived.insert(id.to_string());
                            out.changed = out.archived_changed || was_active;
                        }
                    }
                }
            }
            "session_removed" => {
                if let (Some(id), Some(entry)) = (
                    event.get("session").and_then(Value::as_str),
                    self.machines.get_mut(machine),
                ) {
                    (out.changed, out.archived_changed) = entry.remove(id);
                }
            }
            "layout_changed" => out.layout_changed = true,
            _ => {}
        }
        out
    }

    ///
    pub fn offline(&mut self, machine: &str) -> bool {
        let Some(entry) = self.machines.get_mut(machine) else { return false };
        if entry.offline {
            return false;
        }
        let active = std::mem::take(&mut entry.active);
        entry.active = active.into_iter().map(|(id, s)| (id, snapshot(s))).collect();
        entry.runtime_source = None;
        entry.offline = true;
        true
    }

    pub fn live(&mut self, machine: &str) -> bool {
        match self.machines.get_mut(machine) {
            Some(entry) if entry.offline => {
                entry.offline = false;
                true
            }
            _ => false,
        }
    }

    pub fn forget(&mut self, machine: &str) -> bool {
        self.machines.remove(machine).is_some()
    }

    ///
    pub fn view(&self, layout: &LayoutView, has_icon: &dyn Fn(&str) -> bool) -> View {
        let inputs: Vec<MachineSessions<'_>> = self
            .machines
            .iter()
            .map(|(name, entry)| {
                let mut sessions: Vec<&Session> = entry.active.values().collect();
                sessions.sort_by(|a, b| (a.created_at, a.id.as_str()).cmp(&(b.created_at, b.id.as_str())));
                MachineSessions {
                    machine: name,
                    sessions,
                    runtime_source: entry.runtime_source.as_ref(),
                    core_build: entry.core_build.as_deref(),
                    offline: entry.offline,
                }
            })
            .collect();
        session_rows::build(&inputs, layout, has_icon)
    }

    pub fn view_with_serve_layout(&self) -> View {
        let view = self.view(&LayoutView::default(), &|_| false);
        match &self.serve_layout {
            Some(layout) => layout.apply(view),
            None => view,
        }
    }

    pub fn set_serve_layout(&mut self, layout: Option<ServeLayout>) -> bool {
        if self.serve_layout == layout {
            return false;
        }
        self.serve_layout = layout;
        true
    }

    pub fn archived_rows(machine: &str, sessions: Vec<Value>) -> (Vec<Row>, usize) {
        let mut skipped = 0;
        let archived: Vec<Session> = sessions
            .into_iter()
            .filter(|value| value.get("archived") == Some(&Value::Bool(true)))
            .filter_map(|value| match serde_json::from_value::<Session>(value) {
                Ok(session) => Some(session),
                Err(_) => {
                    skipped += 1;
                    None
                }
            })
            .collect();
        let input = MachineSessions {
            machine,
            sessions: archived.iter().collect(),
            runtime_source: None,
            core_build: None,
            offline: false,
        };
        (session_rows::build(&[input], &LayoutView::default(), &|_| false).rows, skipped)
    }

    pub fn sessions(&self, machine: &str) -> Vec<&Session> {
        let Some(entry) = self.machines.get(machine) else { return Vec::new() };
        let mut sessions: Vec<&Session> = entry.active.values().collect();
        sessions.sort_by(|a, b| (a.created_at, a.id.as_str()).cmp(&(b.created_at, b.id.as_str())));
        sessions
    }

    pub fn archived_ids(&self, machine: Option<&str>) -> BTreeMap<String, Vec<String>> {
        self.machines
            .iter()
            .filter(|(name, _)| machine.is_none_or(|m| m == name.as_str()))
            .map(|(name, entry)| (name.clone(), entry.archived.iter().cloned().collect()))
            .collect()
    }

    ///
    /// ```json
    /// ```
    pub fn export(&self) -> Value {
        let machines: serde_json::Map<String, Value> = self
            .machines
            .iter()
            .map(|(name, entry)| {
                let sessions: Vec<Session> = entry.active.values().cloned().map(snapshot).collect();
                let mut out = json!({ "sessions": sessions, "archived": entry.archived });
                if let Some(build) = &entry.core_build {
                    out["core_build"] = json!(build);
                }
                (name.clone(), out)
            })
            .collect();
        let mut out = json!({ "version": CACHE_VERSION, "machines": machines });
        if let Some(layout) = &self.serve_layout {
            out["serve_layout"] = serde_json::to_value(layout).unwrap_or(Value::Null);
        }
        out
    }

    ///
    pub fn import(&mut self, cache: Value) -> Result<Vec<String>> {
        let version = cache.get("version").and_then(Value::as_u64).context("离线缓存没有版本")?;
        ensure!(version == CACHE_VERSION, "不认识的离线缓存版本：{version}");
        if self.serve_layout.is_none() {
            self.serve_layout = cache.get("serve_layout").and_then(|v| serde_json::from_value(v.clone()).ok());
        }
        let Some(Value::Object(machines)) = cache.get("machines").cloned() else {
            return Ok(Vec::new());
        };
        let mut imported = Vec::new();
        for (name, mut record) in machines {
            if name.is_empty() || self.machines.contains_key(&name) {
                continue;
            }
            let sessions = match record.get_mut("sessions").map(Value::take) {
                Some(Value::Array(list)) => list,
                _ => Vec::new(),
            };
            let (active, mut archived, _) = split(sessions);
            archived.extend(
                record
                    .get("archived")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .map(str::to_string),
            );
            let entry = Machine {
                active: active
                    .into_iter()
                    .filter(|s| !archived.contains(s.id.as_str()))
                    .map(|s| (s.id.to_string(), snapshot(s)))
                    .collect(),
                archived,
                offline: true,
                core_build: record.get("core_build").and_then(Value::as_str).map(str::to_string),
                runtime_source: None,
            };
            self.machines.insert(name.clone(), entry);
            imported.push(name);
        }
        Ok(imported)
    }

    pub fn call(&mut self, request: Value) -> Value {
        match self.try_call(request) {
            Ok(value) => json!({ "version": 1, "value": value }),
            Err(error) => json!({ "version": 1, "error": format!("{error:#}") }),
        }
    }

    ///
    /// |---|---|---|
    /// | `live` | `machine` | `{"changed":b}` |
    /// | `forget` | `machine` | `{"changed":b}` |
    /// | `machines` | — | `{"machines":[{"machine","offline","active","archived","core_build"}]}` |
    pub fn try_call(&mut self, mut request: Value) -> Result<Value> {
        ensure!(request.get("version") == Some(&json!(1)), "unsupported domain ABI version");
        let method = request.get("method").and_then(Value::as_str).context("missing method")?.to_string();
        let machine = |request: &Value| -> Result<String> {
            let name = request.get("machine").and_then(Value::as_str).context("missing machine")?;
            ensure!(!name.is_empty(), "missing machine");
            Ok(name.to_string())
        };
        match method.as_str() {
            "reset" => {
                let name = machine(&request)?;
                let sessions = match request.get_mut("sessions").map(Value::take) {
                    Some(Value::Array(list)) => list,
                    Some(Value::Null) | None => Vec::new(),
                    Some(_) => bail!("sessions must be an array"),
                };
                let (active, mut archived, skipped) = split(sessions);
                archived.extend(
                    request
                        .get("archived")
                        .and_then(Value::as_array)
                        .into_iter()
                        .flatten()
                        .filter_map(Value::as_str)
                        .map(str::to_string),
                );
                let core_build = request.get("core_build").and_then(Value::as_str).map(str::to_string);
                let source = match request.get("source") {
                    Some(Value::Null) | None => None,
                    Some(value) => Some(serde_json::from_value::<RuntimeSource>(value.clone()).context("invalid source")?),
                };
                let summary = self.replace(&name, active, archived, core_build, source);
                Ok(json!({"active": summary.active, "archived": summary.archived, "skipped": skipped}))
            }
            "apply" => {
                let name = machine(&request)?;
                let applied = self.apply(&name, request.get("event").unwrap_or(&Value::Null));
                Ok(json!({
                    "event": applied.event,
                    "changed": applied.changed,
                    "layout_changed": applied.layout_changed,
                    "skipped": applied.skipped,
                    "archived_changed": applied.archived_changed,
                }))
            }
            "offline" => {
                let name = machine(&request)?;
                let changed = self.offline(&name);
                let kept = self.machines.get(&name).map_or(0, |m| m.active.len());
                Ok(json!({"changed": changed, "kept": kept}))
            }
            "live" => Ok(json!({"changed": self.live(&machine(&request)?)})),
            "forget" => Ok(json!({"changed": self.forget(&machine(&request)?)})),
            "rows" if request.get("layout_view").is_none_or(Value::is_null) && self.serve_layout.is_some() => {
                Ok(serde_json::to_value(self.view_with_serve_layout())?)
            }
            "rows" => {
                let layout = LayoutView::from_value(request.get_mut("layout_view").map(Value::take).unwrap_or(Value::Null));
                let icons: HashSet<String> = request
                    .get("icons")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect();
                Ok(serde_json::to_value(self.view(&layout, &|name| icons.contains(name)))?)
            }
            "sessions" => {
                let name = machine(&request)?;
                let entry = self.machines.get(&name);
                Ok(json!({
                    "sessions": self.sessions(&name),
                    "offline": entry.is_some_and(|m| m.offline),
                    "known": entry.is_some(),
                }))
            }
            "serve_layout" => {
                let layout = match request.get_mut("view").map(Value::take) {
                    Some(Value::Null) | None => None,
                    Some(view) => Some(ServeLayout::from_view(view).context("invalid serve view")?),
                };
                Ok(json!({"changed": self.set_serve_layout(layout)}))
            }
            "archived_rows" => {
                let name = machine(&request)?;
                let sessions = match request.get_mut("sessions").map(Value::take) {
                    Some(Value::Array(list)) => list,
                    Some(Value::Null) | None => Vec::new(),
                    Some(_) => bail!("sessions must be an array"),
                };
                let (rows, skipped) = Self::archived_rows(&name, sessions);
                Ok(json!({"rows": rows, "skipped": skipped}))
            }
            "archived_ids" => {
                let only = request.get("machine").and_then(Value::as_str);
                Ok(json!({"archived": self.archived_ids(only)}))
            }
            "machines" => Ok(json!({"machines": self.machines.iter().map(|(name, entry)| json!({
                "machine": name,
                "offline": entry.offline,
                "active": entry.active.len(),
                "archived": entry.archived.len(),
                "core_build": entry.core_build,
            })).collect::<Vec<_>>()})),
            "export" => Ok(self.export()),
            "import" => {
                let cache = request.get_mut("cache").map(Value::take).context("missing cache")?;
                Ok(json!({"imported": self.import(cache)?}))
            }
            other => bail!("unknown directory method: {other}"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session(id: &str, created: u64, archived: bool) -> Value {
        let mut v = json!({
            "id": id, "title": id, "created_at": created, "kind": "terminal",
            "command": ["zsh"], "cwd": "/w", "state": "busy", "what": "cargo test",
            "liveness": "hosted", "socket": "/tmp/h.sock", "pid": 7,
            "agent": {"tool": "claude", "id": format!("t-{id}"), "cwd": "/w"},
            "touched": ["/w/a.rs", "/w/b.rs"],
        });
        if archived {
            v["archived"] = json!(true);
        }
        v
    }

    fn call(dir: &mut SessionDirectory, mut request: Value) -> Value {
        request["version"] = json!(1);
        let out = dir.call(request);
        assert!(out.get("error").is_none(), "{out}");
        out["value"].clone()
    }

    fn rows(dir: &mut SessionDirectory) -> Vec<Value> {
        call(dir, json!({"method": "rows"}))["rows"].as_array().unwrap().clone()
    }

    fn keys(dir: &mut SessionDirectory) -> Vec<String> {
        let mut keys: Vec<String> = rows(dir).iter().map(|r| r["key"].as_str().unwrap().to_string()).collect();
        keys.sort();
        keys
    }

    #[test]
    fn events_add_change_and_remove_rows() {
        let mut dir = SessionDirectory::new();
        let reset = call(&mut dir, json!({"method": "reset", "machine": "core", "sessions": [session("a", 1, false)]}));
        assert_eq!(reset, json!({"active": 1, "archived": 0, "skipped": 0}));
        assert_eq!(keys(&mut dir), ["core/a"]);

        let added = call(&mut dir, json!({"method": "apply", "machine": "core",
            "event": {"event": "session_added", "session": session("b", 2, false)}}));
        assert_eq!(added["changed"], true);
        assert_eq!(keys(&mut dir), ["core/a", "core/b"]);

        let mut renamed = session("b", 2, false);
        renamed["title"] = json!("改过名");
        renamed["renamed"] = json!(true);
        let line = json!({"event": "session_changed", "session": renamed}).to_string();
        let changed = call(&mut dir, json!({"method": "apply", "machine": "core", "event": line}));
        assert_eq!(changed["changed"], true);
        assert!(rows(&mut dir).iter().any(|r| r["name"] == "改过名"));
        let again = call(&mut dir, json!({"method": "apply", "machine": "core",
            "event": {"event": "session_changed", "session": renamed}}));
        assert_eq!(again["changed"], false);

        let removed = call(&mut dir, json!({"method": "apply", "machine": "core",
            "event": {"event": "session_removed", "session": "a"}}));
        assert_eq!(removed["changed"], true);
        assert_eq!(keys(&mut dir), ["core/b"]);

        let layout = call(&mut dir, json!({"method": "apply", "machine": "core",
            "event": {"event": "layout_changed", "revision": 3}}));
        assert_eq!((layout["changed"].clone(), layout["layout_changed"].clone()), (json!(false), json!(true)));
        let other = call(&mut dir, json!({"method": "apply", "machine": "core",
            "event": {"event": "remote_changed", "remote": {}}}));
        assert_eq!(other["changed"], false);
        assert_eq!(other["event"], "remote_changed");
    }

    #[test]
    fn archive_and_unarchive_move_between_rows_and_ids() {
        let mut dir = SessionDirectory::new();
        call(&mut dir, json!({"method": "reset", "machine": "local", "sessions": [session("a", 1, false), session("z", 0, true)]}));
        assert_eq!(keys(&mut dir), ["local/a"]);
        assert_eq!(call(&mut dir, json!({"method": "archived_ids"}))["archived"], json!({"local": ["z"]}));

        let archived = call(&mut dir, json!({"method": "apply", "machine": "local",
            "event": {"event": "session_changed", "session": session("a", 1, true)}}));
        assert_eq!((archived["changed"].clone(), archived["archived_changed"].clone()), (json!(true), json!(true)));
        assert!(keys(&mut dir).is_empty(), "归档的那条不能再出现在行里");
        let again = call(&mut dir, json!({"method": "apply", "machine": "local",
            "event": {"event": "session_changed", "session": session("a", 1, true)}}));
        assert_eq!((again["changed"].clone(), again["archived_changed"].clone()), (json!(false), json!(false)));
        assert_eq!(call(&mut dir, json!({"method": "archived_ids", "machine": "local"}))["archived"], json!({"local": ["a", "z"]}));

        let back = call(&mut dir, json!({"method": "apply", "machine": "local",
            "event": {"event": "session_changed", "session": session("z", 0, false)}}));
        assert_eq!((back["changed"].clone(), back["archived_changed"].clone()), (json!(true), json!(true)));
        let renamed = call(&mut dir, json!({"method": "apply", "machine": "local",
            "event": {"event": "session_changed", "session": session("z", 5, false)}}));
        assert_eq!((renamed["changed"].clone(), renamed["archived_changed"].clone()), (json!(true), json!(false)));
        let gone = call(&mut dir, json!({"method": "apply", "machine": "local",
            "event": {"event": "session_removed", "session": "a"}}));
        assert_eq!((gone["changed"].clone(), gone["archived_changed"].clone()), (json!(true), json!(true)), "删掉一条归档的");
        call(&mut dir, json!({"method": "apply", "machine": "local",
            "event": {"event": "session_changed", "session": session("a", 1, true)}}));
        assert_eq!(keys(&mut dir), ["local/z"]);
        assert_eq!(call(&mut dir, json!({"method": "archived_ids"}))["archived"], json!({"local": ["a"]}));

        let odd = call(&mut dir, json!({"method": "apply", "machine": "local",
            "event": {"event": "session_changed", "session": {"id": "z", "archived": true, "kind": "hologram"}}}));
        assert_eq!((odd["changed"].clone(), odd["skipped"].clone(), odd["archived_changed"].clone()),
            (json!(true), json!(true), json!(true)));
        assert!(keys(&mut dir).is_empty());
    }

    fn serve_view() -> Value {
        json!({
            "workspaces": [{"id": "w", "name": "工作", "current": true, "tag_colors": {"x": "red"}}],
            "rows": [
                {"key": "local/a", "machine": "local", "session": "a", "name": "a", "kind": "terminal", "cwd": "/w",
                 "workspace": "w", "folder": "组", "priority": 3, "tags": ["x"], "status": "doing", "rank": 1},
                {"key": "local/b", "machine": "local", "session": "b", "name": "b", "kind": "web", "cwd": "/inherited",
                 "workspace": "w", "folder": "组/子", "icon": "fav", "suspended": true, "user_note": "记一笔", "rank": 3},
                {"key": "local/old", "machine": "local", "session": "old", "name": "old", "kind": "terminal",
                 "archived": true, "workspace": "w", "rank": 3},
            ],
            "trees": [{"workspace": "w", "nodes": [
                {"kind": "folder", "id": "f", "name": "组", "depth": 0, "count": 2, "collapsed": true},
                {"kind": "session", "id": "local/a", "depth": 1},
                {"kind": "session", "id": "local/old", "depth": 1},
                {"kind": "folder", "id": "g", "name": "子", "depth": 1, "count": 1},
                {"kind": "session", "id": "local/b", "depth": 2},
                {"kind": "session", "id": "local/c", "depth": 0, "temporary": true},
            ]}],
            "archived_truncated": true,
        })
    }

    fn web(id: &str, created: u64) -> Value {
        json!({"id": id, "title": id, "created_at": created, "kind": "web", "url": format!("https://example.test/{id}"),
            "state": "idle", "liveness": "restorable"})
    }

    #[test]
    fn a_serve_layout_decorates_rows_and_prunes_vanished_tree_cells() {
        let mut dir = SessionDirectory::new();
        call(&mut dir, json!({"method": "reset", "machine": "local", "sessions": [session("a", 1, false), web("b", 2), session("c", 3, false), session("new", 4, false)]}));
        assert_eq!(call(&mut dir, json!({"method": "serve_layout", "view": serve_view()}))["changed"], true);
        assert_eq!(call(&mut dir, json!({"method": "serve_layout", "view": serve_view()}))["changed"], false);
        let view = call(&mut dir, json!({"method": "rows"}));
        assert_eq!(view["workspaces"][0]["tag_colors"]["x"], "red");
        let rows = view["rows"].as_array().unwrap();
        let order: Vec<&str> = rows.iter().map(|r| r["key"].as_str().unwrap()).collect();
        assert_eq!(order, ["local/a", "local/c", "local/new", "local/b"]);
        let a = &rows[0];
        assert_eq!((a["workspace"].clone(), a["folder"].clone(), a["priority"].clone(), a["status"].clone(), a["cwd"].clone()),
            (json!("w"), json!("组"), json!(3), json!("doing"), json!("/w")));
        let b = &rows[3];
        assert_eq!((b["icon"].clone(), b["suspended"].clone(), b["user_note"].clone(), b["cwd"].clone()),
            (json!("fav"), json!(true), json!("记一笔"), json!("/inherited")), "网页没有自己的目录：用继承来的");
        assert!(rows[2].get("workspace").is_none(), "布局里还没有的新会话：没有归属");
        let nodes: Vec<&str> = view["trees"][0]["nodes"].as_array().unwrap().iter().map(|n| n["id"].as_str().unwrap()).collect();
        assert_eq!(nodes, ["f", "local/a", "g", "local/b", "local/c"], "归档的格子不画");
        assert_eq!(view["trees"][0]["nodes"][0]["count"], 2, "归档的本来就不算数");

        call(&mut dir, json!({"method": "apply", "machine": "local",
            "event": {"event": "session_changed", "session": {"id": "b", "title": "b", "created_at": 2, "kind": "web",
                "url": "https://example.test/b", "state": "idle", "liveness": "restorable", "archived": true}}}));
        call(&mut dir, json!({"method": "apply", "machine": "local", "event": {"event": "session_removed", "session": "c"}}));
        let after = call(&mut dir, json!({"method": "rows"}));
        let nodes = after["trees"][0]["nodes"].as_array().unwrap();
        let ids: Vec<&str> = nodes.iter().map(|n| n["id"].as_str().unwrap()).collect();
        assert_eq!(ids, ["f", "local/a", "g"]);
        assert_eq!((nodes[0]["count"].clone(), nodes[2].get("count").cloned()), (json!(1), None));
        assert_eq!(nodes[0]["collapsed"], true);

        let mac = call(&mut dir, json!({"method": "rows", "layout_view": {"currentID": "m", "list": [{"id": "m", "name": "Mac", "members": ["a"]}]}}));
        assert_eq!(mac["workspaces"][0]["id"], "m");
        assert_eq!(mac["rows"].as_array().unwrap().iter().find(|r| r["key"] == "local/a").unwrap()["workspace"], "m");

        let cache = call(&mut dir, json!({"method": "export"}));
        assert!(cache["serve_layout"]["rows"]["local/a"].is_object());
        assert!(cache["serve_layout"]["rows"].get("local/old").is_none());
        let mut cold = SessionDirectory::new();
        call(&mut cold, json!({"method": "import", "cache": cache}));
        assert_eq!(call(&mut cold, json!({"method": "rows"}))["workspaces"][0]["id"], "w");
        assert_eq!(call(&mut dir, json!({"method": "serve_layout", "view": null}))["changed"], true);
        assert!(call(&mut dir, json!({"method": "rows"}))["workspaces"].as_array().unwrap().is_empty());
        assert!(call(&mut dir, json!({"method": "export"})).get("serve_layout").is_none(), "没布局时缓存一个字节不变");
        assert!(dir.call(json!({"version": 1, "method": "serve_layout", "view": {"rows": "nope"}}))["error"].is_string());
    }

    #[test]
    fn archived_rows_are_built_without_touching_the_directory() {
        let mut dir = SessionDirectory::new();
        call(&mut dir, json!({"method": "reset", "machine": "local", "sessions": [session("live", 1, false)]}));
        let mut renamed = session("old", 0, true);
        renamed["title"] = json!("改过的名字");
        renamed["renamed"] = json!(true);
        let out = call(&mut dir, json!({"method": "archived_rows", "machine": "local",
            "sessions": [session("live", 1, false), renamed, {"id": "q", "kind": "hologram", "archived": true}]}));
        let rows = out["rows"].as_array().unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!((rows[0]["key"].clone(), rows[0]["name"].clone(), rows[0]["archived"].clone(), rows[0]["created"].clone()),
            (json!("local/old"), json!("改过的名字"), json!(true), json!(0)));
        assert_eq!(out["skipped"], 1);
        assert_eq!(keys(&mut dir), ["local/live"], "目录没被碰");
        assert_eq!(call(&mut dir, json!({"method": "archived_ids"}))["archived"], json!({"local": []}));
    }

    #[test]
    fn offline_keeps_only_idle_snapshots_and_live_reset_restores() {
        let mut dir = SessionDirectory::new();
        call(&mut dir, json!({"method": "reset", "machine": "core", "core_build": "abc",
            "sessions": [session("a", 1, false), session("old", 0, true)]}));
        let live = rows(&mut dir);
        assert_eq!((live[0]["state"].clone(), live[0]["restorable"].clone()), (json!("busy"), Value::Null));
        assert!(live[0].get("offline").is_none());

        let off = call(&mut dir, json!({"method": "offline", "machine": "core"}));
        assert_eq!(off, json!({"changed": true, "kept": 1}));
        let row = rows(&mut dir)[0].clone();
        assert_eq!(row["offline"], true);
        assert_eq!((row["state"].clone(), row["rank"].clone()), (json!("idle"), json!(3)));
        assert!(row.get("restorable").is_none() && row.get("touched").is_none() && row.get("stale_host").is_none());
        assert_eq!(call(&mut dir, json!({"method": "archived_ids"}))["archived"], json!({"core": ["old"]}),
            "归档 id 照留：账号布局里指着它的格子靠它藏");
        assert!(rows(&mut dir).iter().all(|r| r["key"] != "core/old"), "归档的不进行");
        assert_eq!(call(&mut dir, json!({"method": "offline", "machine": "core"}))["changed"], false);

        assert_eq!(call(&mut dir, json!({"method": "live", "machine": "core"}))["changed"], true);
        call(&mut dir, json!({"method": "reset", "machine": "core", "sessions": [session("a", 1, false)]}));
        let back = rows(&mut dir)[0].clone();
        assert!(back.get("offline").is_none());
        assert_eq!(back["state"], "busy");
        let status = call(&mut dir, json!({"method": "machines"}));
        assert_eq!(status["machines"][0]["core_build"], "abc", "reset 不给基线就沿用");
    }

    #[test]
    fn reset_takes_archived_ids_alongside_an_active_only_list() {
        let mut dir = SessionDirectory::new();
        let out = call(&mut dir, json!({"method": "reset", "machine": "core",
            "sessions": [session("a", 1, false), session("b", 2, true)], "archived": ["c", "a"],
            "source": {"protocol": 1, "resource": "r", "root": "root", "incarnation": "i"}}));
        assert_eq!(out, json!({"active": 0, "archived": 3, "skipped": 0}), "两边都有的以归档为准");
        call(&mut dir, json!({"method": "reset", "machine": "core", "sessions": [session("d", 1, false)]}));
        let row = rows(&mut dir)[0].clone();
        assert_eq!(row["runtime_source"]["resource"], "r", "reset 不给来源就沿用");
        assert_eq!(call(&mut dir, json!({"method": "archived_ids"}))["archived"], json!({"core": []}));
    }

    #[test]
    fn sessions_return_one_machines_active_list_and_offline_snapshots() {
        let mut dir = SessionDirectory::new();
        let mut secret = session("b", 2, false);
        secret["env"] = json!([["API_KEY", "do-not-cache"]]);
        secret["login"] = json!(true);
        call(&mut dir, json!({"method": "reset", "machine": "core",
            "sessions": [secret, session("a", 1, false), session("old", 0, true)]}));
        call(&mut dir, json!({"method": "reset", "machine": "other", "sessions": [session("x", 1, false)]}));

        let live = call(&mut dir, json!({"method": "sessions", "machine": "core"}));
        assert_eq!((live["offline"].clone(), live["known"].clone()), (json!(false), json!(true)));
        let ids: Vec<&str> = live["sessions"].as_array().unwrap().iter().map(|s| s["id"].as_str().unwrap()).collect();
        assert_eq!(ids, ["a", "b"], "按建出来的先后；归档的、别的机器的都不在");
        let b = &live["sessions"][1];
        assert_eq!((b["state"].clone(), b["liveness"].clone(), b["env"].clone()), (json!("busy"), json!("hosted"), json!([["API_KEY", "do-not-cache"]])));
        assert_eq!(b["agent"]["id"], "t-b", "活着时原样给");

        call(&mut dir, json!({"method": "apply", "machine": "core",
            "event": {"event": "session_changed", "session": session("a", 1, true)}}));
        call(&mut dir, json!({"method": "offline", "machine": "core"}));
        let off = call(&mut dir, json!({"method": "sessions", "machine": "core"}));
        assert_eq!(off["offline"], true);
        let list = off["sessions"].as_array().unwrap();
        assert_eq!(list.len(), 1, "归档过的不再回来");
        let b = &list[0];
        assert_eq!((b["state"].clone(), b["liveness"].clone()), (json!("idle"), json!("restorable")));
        assert!(b.get("env").is_none() && b.get("touched").is_none() && b.get("socket").is_none());
        assert_eq!((b["login"].clone(), b["title"].clone(), b["agent"]["id"].clone()), (json!(true), json!("b"), json!("t-b")));
        let cache = call(&mut dir, json!({"method": "export"})).to_string();
        assert!(!cache.contains("do-not-cache"), "离线缓存不落环境变量");

        let unknown = call(&mut dir, json!({"method": "sessions", "machine": "nope"}));
        assert_eq!(unknown, json!({"sessions": [], "offline": false, "known": false}));
        assert!(dir.call(json!({"version": 1, "method": "sessions"}))["error"].is_string());
    }

    #[test]
    fn forget_drops_the_machine() {
        let mut dir = SessionDirectory::new();
        call(&mut dir, json!({"method": "reset", "machine": "a", "sessions": [session("x", 1, false)]}));
        call(&mut dir, json!({"method": "reset", "machine": "b", "sessions": [session("y", 1, false)]}));
        assert_eq!(call(&mut dir, json!({"method": "forget", "machine": "a"}))["changed"], true);
        assert_eq!(keys(&mut dir), ["b/y"]);
        assert_eq!(call(&mut dir, json!({"method": "forget", "machine": "a"}))["changed"], false);
    }

    #[test]
    fn export_and_import_round_trip_as_offline() {
        let mut dir = SessionDirectory::new();
        let mut building = session("a", 1, false);
        building["progress"] = json!({"state": "normal", "percent": 42});
        call(&mut dir, json!({"method": "reset", "machine": "core", "core_build": "abc",
            "sessions": [building, session("b", 2, false), session("old", 0, true)]}));
        assert_eq!(rows(&mut dir).iter().find(|r| r["key"] == "core/a").unwrap()["progress"]["label"], "进度 42%", "在线时行上带着进度");
        let mut cache = call(&mut dir, json!({"method": "export"}));
        assert_eq!(cache["version"], 1);
        assert_eq!(cache["machines"]["core"]["archived"], json!(["old"]));
        let first = &cache["machines"]["core"]["sessions"][0];
        assert_eq!((first["state"].clone(), first["liveness"].clone()), (json!("idle"), json!("restorable")));
        assert!(first.get("touched").is_none(), "改动路径表不进缓存");
        assert!(first.get("progress").is_none(), "进度不进缓存");
        cache["machines"]["core"]["future"] = json!({"x": 1});
        cache["generated_by"] = json!("later");
        let text = cache.to_string();

        let mut fresh = SessionDirectory::new();
        call(&mut fresh, json!({"method": "reset", "machine": "local", "sessions": [session("l", 1, false)]}));
        let imported = call(&mut fresh, json!({"method": "import", "cache": serde_json::from_str::<Value>(&text).unwrap()}));
        assert_eq!(imported["imported"], json!(["core"]));
        assert_eq!(keys(&mut fresh), ["core/a", "core/b", "local/l"]);
        assert!(rows(&mut fresh).iter().filter(|r| r["machine"] == "core").all(|r| r["offline"] == true));
        assert_eq!(call(&mut fresh, json!({"method": "archived_ids", "machine": "core"}))["archived"], json!({"core": ["old"]}));
        let again = call(&mut fresh, json!({"method": "import", "cache": serde_json::from_str::<Value>(&text).unwrap()}));
        assert_eq!(again["imported"], json!([]));
        let out = fresh.call(json!({"version": 1, "method": "import", "cache": {"version": 99, "machines": {}}}));
        assert!(out["error"].as_str().unwrap().contains("99"));
    }

    #[test]
    fn requests_are_versioned_and_errors_stay_in_the_envelope() {
        let mut dir = SessionDirectory::new();
        assert!(dir.call(json!({"method": "rows"}))["error"].is_string());
        assert!(dir.call(json!({"version": 1, "method": "nope"}))["error"].is_string());
        assert!(dir.call(json!({"version": 1, "method": "reset"}))["error"].is_string());
        let bad = dir.call(json!({"version": 1, "method": "reset", "machine": "m", "sessions": [{"id": "q", "kind": "hologram"}, session("ok", 1, false)]}));
        assert_eq!(bad["value"], json!({"active": 1, "archived": 0, "skipped": 1}), "一条解不开不连累整台");
    }

    #[test]
    fn twelve_thousand_archived_sessions_leave_only_active_rows() {
        let mut list: Vec<Value> = (0..12_000).map(|i| session(&format!("old{i:05}"), i, true)).collect();
        list.extend((0..50).map(|i| session(&format!("live{i:02}"), 20_000 + i, false)));
        let mut dir = SessionDirectory::new();
        let reset = call(&mut dir, json!({"method": "reset", "machine": "local", "sessions": list}));
        assert_eq!(reset, json!({"active": 50, "archived": 12_000, "skipped": 0}));
        let view = call(&mut dir, json!({"method": "rows"}));
        assert_eq!(view["rows"].as_array().unwrap().len(), 50);
        assert!(view.to_string().len() < 64 * 1024);
        let cache = call(&mut dir, json!({"method": "export"})).to_string();
        assert!(cache.len() < 512 * 1024, "缓存里归档只是 id：{}", cache.len());
    }

    #[test]
    fn rows_take_the_layout_view_and_icons_from_the_request() {
        let mut dir = SessionDirectory::new();
        call(&mut dir, json!({"method": "reset", "machine": "local", "sessions": [session("a", 1, false)]}));
        let view = call(&mut dir, json!({"method": "rows", "icons": ["tab-a"],
            "layout_view": {"currentID": "w", "list": [{"id": "w", "name": "工作", "members": ["a"],
                "layout": {"folders": [{"id": "f", "name": "项目"}], "placement": {"a": "f"}, "tags": {"a": ["x"]}}}]}}));
        let row = &view["rows"][0];
        assert_eq!((row["workspace"].clone(), row["folder"].clone(), row["icon"].clone()), (json!("w"), json!("项目"), json!("tab-a")));
        assert_eq!(view["trees"][0]["nodes"].as_array().unwrap().len(), 2);
        assert_eq!(view["workspaces"][0]["current"], true);
    }
}
