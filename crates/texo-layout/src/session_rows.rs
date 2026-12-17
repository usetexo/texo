//!
//!
//!
//!
//!
//!
//!
//!

use std::collections::{BTreeMap, HashMap, HashSet};

use serde::{Deserialize, Serialize};
use texo_proto::broker::RuntimeSource;
use texo_proto::model::Session;

///
#[derive(serde::Deserialize, Default)]
pub struct LayoutView {
    #[serde(default)]
    list: Vec<Workspace>,
    #[serde(rename = "currentID", default)]
    current_id: Option<String>,
}

impl LayoutView {
    pub fn from_value(value: serde_json::Value) -> Self {
        serde_json::from_value(value).unwrap_or_default()
    }
}

#[derive(serde::Deserialize)]
struct Workspace {
    id: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    members: Vec<String>,
    #[serde(default)]
    layout: Layout,
    #[serde(rename = "webProfile", default)]
    web_profile: Option<String>,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(rename = "remoteCwds", default)]
    remote_cwds: Option<HashMap<String, String>>,
}

fn cwds_by_machine(
    local: &Option<String>,
    remote: &Option<HashMap<String, String>>,
) -> BTreeMap<String, String> {
    let mut out: BTreeMap<String, String> = remote
        .iter()
        .flatten()
        .filter(|(_, p)| !p.is_empty())
        .map(|(m, p)| (m.clone(), p.clone()))
        .collect();
    if let Some(p) = local.as_ref().filter(|p| !p.is_empty()) {
        out.insert("local".into(), p.clone());
    }
    out
}

#[derive(serde::Deserialize, Default)]
struct Layout {
    #[serde(default)]
    notes: Option<HashMap<String, Note>>,
    #[serde(default)]
    folders: Vec<Folder>,
    #[serde(default)]
    placement: HashMap<String, String>,
    #[serde(default)]
    order: HashMap<String, i64>,
    #[serde(default)]
    priority: HashMap<String, i64>,
    #[serde(default)]
    tags: HashMap<String, Vec<String>>,
    #[serde(rename = "tagColors", default)]
    tag_colors: BTreeMap<String, String>,
    ///
    ///
    #[serde(default)]
    status: HashMap<String, String>,
    #[serde(rename = "mergedContainers", default)]
    merged_containers: HashSet<String>,
    ///
    #[serde(default)]
    suspended: HashSet<String>,
    #[serde(default)]
    temporary: HashSet<String>,
}

#[derive(serde::Deserialize, Default)]
struct Note {
    text: String,
    #[serde(default)]
    at: Option<f64>,
}

#[derive(serde::Deserialize)]
struct Folder {
    id: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    parent: Option<String>,
    #[serde(default)]
    cwd: Option<String>,
    #[serde(rename = "remoteCwds", default)]
    remote_cwds: Option<HashMap<String, String>>,
    #[serde(default)]
    order: i64,
    #[serde(rename = "webProfile", default)]
    web_profile: Option<String>,
    #[serde(default)]
    collapsed: bool,
}

#[derive(Serialize)]
pub struct ProgramRecordView {
    #[serde(flatten)]
    record: texo_proto::program_status::ProgramRecord,
    description: String,
}

impl From<&texo_proto::program_status::ProgramRecord> for ProgramRecordView {
    fn from(record: &texo_proto::program_status::ProgramRecord) -> Self {
        use texo_proto::program_status::{BlockKind, ProgramState};
        let state = match record.state {
            ProgramState::Idle => "空闲",
            ProgramState::Working => "进行中",
            ProgramState::Blocked => match record.kind {
                Some(BlockKind::Permission) => "等待审批",
                Some(BlockKind::Auth) => "等待登录",
                Some(BlockKind::Question) => "等待回答",
                None => "等待处理",
            },
            ProgramState::Done => "已完成",
            ProgramState::Error => "失败",
        };
        let percent = record.progress.map(|p| format!("{p}%"));
        let description = [record.title.as_deref(), Some(record.id.as_str()),
            record.app.as_ref().or(record.inherited_app.as_ref()).map(String::as_str),
            Some(state), percent.as_deref(), record.msg.as_deref()]
            .into_iter().flatten().filter(|s| !s.is_empty()).collect::<Vec<_>>().join(" · ");
        Self { record: record.clone(), description }
    }
}

#[cfg(test)]
mod program_view_tests {
    use super::*;
    #[test]
    fn program_view_exposes_details_and_zero_progress_together() {
        let record: texo_proto::program_status::ProgramRecord = serde_json::from_value(serde_json::json!({
            "id":"build/test","state":"blocked","kind":"permission","inherited_app":"tool",
            "title":"Tests","progress":0,"msg":"Review?"
        })).unwrap();
        let row = serde_json::to_value(ProgramRecordView::from(&record)).unwrap();
        assert_eq!(row["description"], "Tests · build/test · tool · 等待审批 · 0% · Review?");
        assert_eq!(row["progress"], 0);
        assert_eq!(row["kind"], "permission");
    }
}

#[derive(Serialize)]
pub struct Row {
    pub key: String,
    pub machine: String,
    /// Source captured atomically with the session catalog; absent on legacy brokers.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub runtime_source: Option<RuntimeSource>,
    #[serde(skip_serializing_if="Option::is_none")]
    pub runtime_host:Option<String>,
    pub session: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent: Option<String>,
    pub name: String,
    /// Whether the user supplied the title; controls “restore automatic name”.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub renamed: bool,
    pub state: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub note: String,
    /// User-authored note, distinct from the runtime's waiting/busy explanation.
    #[serde(skip_serializing_if = "String::is_empty")]
    pub user_note: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub user_note_at: Option<f64>,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub folder: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub workspace: String,
    #[serde(skip_serializing_if = "is_zero")]
    pub priority: i64,
    pub rank: u8,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub archived: bool,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub has_transcript: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub cwd: String,
    pub kind: String,
    ///
    #[serde(skip_serializing_if = "String::is_empty")]
    pub icon: String,
    ///
    ///
    #[serde(skip_serializing_if = "String::is_empty")]
    pub url: String,
    /// Rendering is bound to the session machine only by explicit selection.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub on_host: bool,
    /// Owning Core source generation; renderer placement tokens bind to this value.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub web_binding_generation:Option<u64>,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub program: String,
    ///
    #[serde(skip_serializing_if = "String::is_empty")]
    pub dialect: String,
    ///
    #[serde(skip_serializing_if = "String::is_empty")]
    pub sub: String,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
    ///
    #[serde(skip_serializing_if = "String::is_empty")]
    pub profile: String,
    ///
    ///
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub restorable: bool,
    /// Native isDead for every host-backed session, including idle shells without agent handles.
    pub host_dead: bool,
    pub is_shell: bool,
    pub shell_input_ready: bool,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub program_records: Vec<ProgramRecordView>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub shell_commands: Vec<texo_proto::model::ShellCommand>,
    /// A restarted host may reuse the socket path; the PID distinguishes the actual process.
    #[serde(skip_serializing_if = "String::is_empty")]
    pub host_identity: String,
    ///
    pub created: u64,
    ///
    #[serde(skip_serializing_if = "String::is_empty")]
    pub page: String,
    ///
    ///
    ///
    #[serde(skip_serializing_if = "is_zero_usize")]
    pub touched: usize,
    ///
    ///
    ///
    ///
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub stale_host: bool,
    ///
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub suspended: bool,
    ///
    ///
    #[serde(skip_serializing_if = "String::is_empty")]
    pub status: String,
    ///
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub offline: bool,
    ///
    #[serde(skip_serializing_if = "Option::is_none")]
    pub progress: Option<ProgressView>,
}

///
#[derive(Serialize, Debug, PartialEq)]
pub struct ProgressView {
    #[serde(flatten)]
    pub progress: texo_proto::model::TerminalProgress,
    pub label: String,
}

impl ProgressView {
    pub fn of(progress: texo_proto::model::TerminalProgress) -> Self {
        use texo_proto::model::ProgressState::*;
        let number = progress.percent.map(|p| format!("{p}%"));
        let label = match (progress.state, number) {
            (Normal, number) => format!("进度 {}", number.as_deref().unwrap_or("0%")),
            (Indeterminate, _) => "进行中（未报百分比）".into(),
            (Error, Some(number)) => format!("出错，停在 {number}"),
            (Error, None) => "出错".into(),
            (Paused, Some(number)) => format!("已暂停，停在 {number}"),
            (Paused, None) => "已暂停".into(),
        };
        Self { progress, label }
    }
}

///
pub fn is_dead(session: &Session) -> bool {
    if !matches!(
        session.kind,
        texo_proto::SessionKind::Terminal { .. } | texo_proto::SessionKind::AgentStream { .. }
    ) {
        return false;
    }
    if matches!(session.state, texo_proto::model::SessionState::Exited { .. }) {
        return true;
    }
    !matches!(session.liveness, texo_proto::Liveness::Hosted { .. })
}

///
pub fn host_is_stale(session: &Session, core_build: Option<&str>) -> bool {
    if !matches!(session.liveness, texo_proto::Liveness::Hosted { .. }) {
        return false;
    }
    let core = core_build.unwrap_or("unknown");
    match session.host_build.as_deref() {
        None => core != "unknown",
        Some(build) => !texo_proto::version::compatible(build, core),
    }
}

fn basename(arg: &str) -> &str {
    arg.rsplit('/').next().unwrap_or(arg)
}

///
pub fn brand_program(session: &Session) -> String {
    use texo_proto::model::SessionKind;
    match &session.kind {
        SessionKind::AgentStream { command, .. } => match stream_program(command) {
            Some(program) => program.into(),
            None => match agent_reported_program(session) {
                Some(program) => program,
                None => command.first().map(|c| basename(c).to_string()).unwrap_or_default(),
            },
        },
        SessionKind::Terminal { .. } => session.terminal_agent_brand()
            .or(session.foreground.as_deref()).unwrap_or("").into(),
        _ => session.foreground.clone().unwrap_or_default(),
    }
}

///
pub fn agent_reported_program(session: &Session) -> Option<String> {
    let name = session.agent.as_ref()?.tool.as_str();
    (!name.is_empty()).then(|| name.to_string())
}

/// `texo codex-app` → codex, `texo claude-app` / `texo claude-tmux-app` → claude.
pub fn stream_program(command: &[String]) -> Option<&'static str> {
    if command.len() < 2 {
        return None;
    }
    if basename(&command[0]) == "texo-agent" && command.iter().any(|a| a == "--stdio") {
        return Some("texo-agent");
    }
    if basename(&command[0]) != "texo" {
        return None;
    }
    match command[1].as_str() {
        "codex-app" => Some("codex"),
        "claude-app" | "claude-tmux-app" => Some("claude"),
        "opencode-app" => Some("opencode"),
        "deepseek-app" => Some("deepseek"),
        "kimi-app" => Some("kimi"),
        "minimax-app" => Some("minimax"),
        "grok-app" => Some("grok"),
        "antigravity-app" => Some("antigravity"),
        "agent" => Some("coai"),
        _ => None,
    }
}

///
fn sub_of(session: &Session) -> String {
    use texo_proto::model::SessionKind;
    let SessionKind::AgentStream { command, .. } = &session.kind else {
        return String::new();
    };
    if stream_program(command).is_none() {
        return String::new();
    }
    command.get(1).cloned().unwrap_or_default()
}

fn dialect_of(session: &Session) -> String {
    use texo_proto::model::SessionKind;
    let SessionKind::AgentStream { command, .. } = &session.kind else {
        return String::new();
    };
    if stream_program(command).is_some() {
        return "panel".into();
    }
    match command.first().map(|c| basename(c)) {
        Some("claude") => "claude_stream".into(),
        _ => String::new(),
    }
}

fn is_zero(n: &i64) -> bool {
    *n == 0
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct WorkspaceRow {
    pub id: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub web_profile: Option<String>,
    pub current: bool,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub cwds: BTreeMap<String, String>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub tag_colors: BTreeMap<String, String>,
}

///
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct TreeNode {
    pub kind: String,
    pub id: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub name: String,
    pub depth: u8,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub collapsed: bool,
    #[serde(skip_serializing_if = "is_zero_usize")]
    pub count: usize,
    ///
    ///
    #[serde(skip_serializing_if = "Option::is_none")]
    pub web_profile: Option<String>,
    ///
    #[serde(skip_serializing_if = "String::is_empty")]
    pub cwd: String,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub cwds: BTreeMap<String, String>,
    ///
    #[serde(skip_serializing_if = "String::is_empty")]
    pub status: String,
    #[serde(skip_serializing_if = "is_zero")]
    pub priority: i64,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub temporary: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct Tree {
    pub workspace: String,
    pub nodes: Vec<TreeNode>,
}

#[derive(Serialize)]
pub struct View {
    pub workspaces: Vec<WorkspaceRow>,
    pub rows: Vec<Row>,
    ///
    #[serde(default)]
    pub trees: Vec<Tree>,
    ///
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub archived_truncated: bool,
}

fn is_zero_usize(n: &usize) -> bool {
    *n == 0
}

fn sorted_tags(layout: &Layout, node: &str) -> Vec<String> {
    let mut tags = layout.tags.get(node).cloned().unwrap_or_default();
    tags.sort();
    tags.dedup();
    tags
}

fn folder_path(folders: &[Folder], start: &str) -> String {
    let mut id = start.to_string();
    let by_id: HashMap<&str, &Folder> = folders.iter().map(|f| (f.id.as_str(), f)).collect();
    let mut parts: Vec<String> = Vec::new();
    for _ in 0..32 {
        let Some(f) = by_id.get(id.as_str()) else { break };
        parts.push(f.name.clone());
        match f.parent.as_deref() {
            Some(p) if !p.is_empty() => id = p.to_string(),
            _ => break,
        }
    }
    parts.reverse();
    parts.join("/")
}

fn inherited_cwd(folders: &[Folder], start: &str) -> Option<String> {
    let mut id = start.to_string();
    let by_id: HashMap<&str, &Folder> = folders.iter().map(|f| (f.id.as_str(), f)).collect();
    for _ in 0..32 {
        let f = by_id.get(id.as_str())?;
        if let Some(cwd) = f.cwd.as_deref().filter(|c| !c.is_empty()) {
            return Some(cwd.to_string());
        }
        match f.parent.as_deref() {
            Some(p) if !p.is_empty() => id = p.to_string(),
            _ => return None,
        }
    }
    None
}

pub fn rank_of(session: &Session) -> (u8, String, String) {
    use texo_proto::model::SessionState as S;
    match &session.state {
        S::Waiting { why } => (0, "waiting".into(), why.clone().unwrap_or_default()),
        S::Busy { what } => (1, "busy".into(), what.clone().unwrap_or_default()),
        S::Exited { code } => (2, "exited".into(), format!("退出码 {code}")),
        S::Idle => (3, "idle".into(), String::new()),
        S::Scheduled { .. } => (3, "scheduled".into(), "等定时唤醒".into()),
    }
}


///
fn sanitize(raw: &str) -> String {
    const ALLOWED: &str = "abcdefghijklmnopqrstuvwxyz0123456789.-_";
    let cleaned: String = raw
        .to_lowercase()
        .chars()
        .map(|c| if ALLOWED.contains(c) { c } else { '_' })
        .collect();
    if cleaned.chars().count() <= 60 {
        return cleaned;
    }
    let head: String = cleaned.chars().take(48).collect();
    let mut hash: u64 = 0xCBF2_9CE4_8422_2325;
    for byte in raw.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x100_0000_01B3);
    }
    format!("{head}-{}", base36(hash))
}

fn base36(mut value: u64) -> String {
    const DIGITS: &[u8] = b"0123456789abcdefghijklmnopqrstuvwxyz";
    if value == 0 {
        return "0".into();
    }
    let mut out = Vec::new();
    while value > 0 {
        out.push(DIGITS[(value % 36) as usize]);
        value /= 36;
    }
    out.reverse();
    String::from_utf8(out).unwrap_or_default()
}

fn site_key(url: &str) -> Option<String> {
    let after = url.split_once("://")?.1;
    let authority = after.split(['/', '?', '#']).next()?;
    let host_port = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
    if host_port.is_empty() {
        return None;
    }
    Some(sanitize(host_port))
}

///
///
fn icon_key(has_icon: &dyn Fn(&str) -> bool, layout_key: &str, url: &str) -> String {
    let session = format!("tab-{}", sanitize(layout_key));
    if has_icon(&session) {
        return session;
    }
    if let Some(site) = site_key(url)
        && has_icon(&site)
    {
        return site;
    }
    String::new()
}


const BAND_STRIDE: i64 = 1 << 20;
const UNRANKED: i64 = BAND_STRIDE - 1;
const TRAILING: i64 = i64::MAX / 2;

const KIND_FOLDER: i64 = 0;
const KIND_SESSION: i64 = 2;

struct TreeSession {
    layout_key: String,
    created_at: u64,
    key: String,
    archived: bool,
}

struct Child<'a> {
    kind: i64,
    id: &'a str,
    name: &'a str,
    created_at: u64,
    rank: i64,
}

///
fn manual_key<'a>(c: &Child<'a>) -> (i64, i64, &'a str, u64, &'a str) {
    (c.rank, c.kind, c.name, c.created_at, c.id)
}

fn rank_in(layout: &Layout, id: &str, kind: i64, container: Option<&str>, stored: Option<i64>) -> i64 {
    let merged = layout.merged_containers.contains(container.unwrap_or(""));
    let _ = id;
    if merged {
        stored.unwrap_or(TRAILING)
    } else {
        stored.unwrap_or(UNRANKED) + kind * BAND_STRIDE
    }
}

fn folder_node(layout: &Layout, folder: &Folder, depth: u8) -> TreeNode {
    TreeNode {
        kind: "folder".into(),
        id: folder.id.clone(),
        name: folder.name.clone(),
        depth,
        collapsed: folder.collapsed,
        count: 0,
        cwd: folder.cwd.clone().unwrap_or_default(),
        cwds: cwds_by_machine(&folder.cwd, &folder.remote_cwds),
        web_profile: folder.web_profile.clone(),
        status: layout.status.get(&folder.id).cloned().unwrap_or_default(),
        priority: layout.priority.get(&folder.id).copied().unwrap_or(0),
        tags: sorted_tags(layout, &folder.id),
        temporary: false,
    }
}

///
///
fn build_tree(ws: &Workspace, sessions: &[TreeSession]) -> Tree {
    let layout = &ws.layout;
    let known: HashSet<&str> = layout.folders.iter().map(|f| f.id.as_str()).collect();
    let mut folder_by_id: HashMap<&str, &Folder> = HashMap::new();
    for folder in &layout.folders {
        folder_by_id.entry(folder.id.as_str()).or_insert(folder);
    }

    let mut sessions_in: HashMap<Option<&str>, Vec<&TreeSession>> = HashMap::new();
    for entry in sessions {
        let placed = layout
            .placement
            .get(entry.layout_key.as_str())
            .map(String::as_str)
            .filter(|f| known.contains(f));
        sessions_in.entry(placed).or_default().push(entry);
    }

    let mut nodes = Vec::new();
    let mut visited: HashSet<&str> = HashSet::new();

    fn walk<'a>(
        layout: &'a Layout,
        folder_by_id: &HashMap<&'a str, &'a Folder>,
        sessions_in: &HashMap<Option<&'a str>, Vec<&'a TreeSession>>,
        container: Option<&'a str>,
        depth: u8,
        visited: &mut HashSet<&'a str>,
        out: &mut Vec<TreeNode>,
    ) -> usize {
        if depth > 32 {
            return 0;
        }
        let mut children: Vec<Child<'a>> = Vec::new();
        for folder in layout.folders.iter().filter(|f| {
            f.parent.as_deref().filter(|p| !p.is_empty()) == container && !visited.contains(f.id.as_str())
        }) {
            children.push(Child {
                kind: KIND_FOLDER,
                id: &folder.id,
                name: &folder.name,
                created_at: 0,
                rank: rank_in(layout, &folder.id, KIND_FOLDER, container, Some(folder.order)),
            });
        }
        let mut entry_by_key: HashMap<&str, &TreeSession> = HashMap::new();
        for entry in sessions_in.get(&container).into_iter().flatten() {
            entry_by_key.entry(entry.layout_key.as_str()).or_insert(entry);
            children.push(Child {
                kind: KIND_SESSION,
                id: &entry.layout_key,
                name: "",
                created_at: entry.created_at,
                rank: rank_in(
                    layout,
                    &entry.layout_key,
                    KIND_SESSION,
                    container,
                    layout.order.get(entry.layout_key.as_str()).copied(),
                ),
            });
        }
        children.sort_by(|a, b| manual_key(a).cmp(&manual_key(b)));

        let mut count = 0;
        for child in children {
            if child.kind == KIND_FOLDER {
                let folder = folder_by_id[child.id];
                visited.insert(&folder.id);
                let at = out.len();
                out.push(folder_node(layout, folder, depth));
                let inner = walk(layout, folder_by_id, sessions_in, Some(&folder.id), depth + 1, visited, out);
                out[at].count = inner;
                count += inner;
            } else {
                let entry = entry_by_key[child.id];
                out.push(TreeNode {
                    kind: "session".into(),
                    id: entry.key.clone(),
                    name: String::new(),
                    depth,
                    collapsed: false,
                    count: 0,
                    cwd: String::new(),
                    cwds: BTreeMap::new(),
                    web_profile: None,
                    status: String::new(),
                    priority: 0,
                    tags: Vec::new(),
                    temporary: container.is_none() && layout.temporary.contains(entry.layout_key.as_str()),
                });
                if !entry.archived {
                    count += 1;
                }
            }
        }
        count
    }

    walk(layout, &folder_by_id, &sessions_in, None, 0, &mut visited, &mut nodes);

    loop {
        let orphan = layout
            .folders
            .iter()
            .find(|f| !visited.contains(f.id.as_str()))
            .map(|f| f.id.as_str());
        let Some(id) = orphan else { break };
        let folder = folder_by_id[id];
        visited.insert(&folder.id);
        let at = nodes.len();
        nodes.push(folder_node(layout, folder, 0));
        let inner = walk(layout, &folder_by_id, &sessions_in, Some(&folder.id), 1, &mut visited, &mut nodes);
        nodes[at].count = inner;
    }

    let (temporary, saved): (Vec<TreeNode>, Vec<TreeNode>) = nodes.into_iter().partition(|n| n.temporary);
    let nodes = saved.into_iter().chain(temporary).collect();

    Tree { workspace: ws.id.clone(), nodes }
}

fn url_of(session: &Session) -> String {
    match &session.kind {
        texo_proto::SessionKind::Web { url, .. } if url != texo_proto::model::BLANK_PAGE => {
            url.clone()
        }
        _ => String::new(),
    }
}

pub struct MachineSessions<'a> {
    pub machine: &'a str,
    pub sessions: Vec<&'a Session>,
    pub runtime_source: Option<&'a RuntimeSource>,
    pub core_build: Option<&'a str>,
    pub offline: bool,
}

pub fn build(
    machines: &[MachineSessions<'_>],
    layout: &LayoutView,
    has_icon: &dyn Fn(&str) -> bool,
) -> View {
    let ws = layout;

    let workspaces_out: Vec<WorkspaceRow> = ws
        .list
        .iter()
        .map(|w| WorkspaceRow {
            id: w.id.clone(),
            name: w.name.clone(),
            web_profile: w.web_profile.clone(),
            current: Some(&w.id) == ws.current_id.as_ref(),
            cwds: cwds_by_machine(&w.cwd, &w.remote_cwds),
            tag_colors: w.layout.tag_colors.clone(),
        })
        .collect();

    let mut owners: HashMap<&str, &Workspace> = HashMap::new();
    for w in &ws.list {
        for member in &w.members {
            owners.entry(member.as_str()).or_insert(w);
        }
    }

    let mut rows = Vec::new();
    let mut in_workspace: HashMap<String, Vec<TreeSession>> = HashMap::new();
    for input in machines {
        let machine = input.machine;
        for &s in &input.sessions {
            if s.is_tui_view() {
                continue;
            }
            let layout_key = if machine == "local" {
                s.id.to_string()
            } else {
                format!("{machine}/{}", s.id)
            };

            let owner = owners.get(layout_key.as_str()).copied();

            let (folder, priority, cwd_from_tree, tags, suspended, status) = match owner {
                Some(w) => {
                    let fid = w.layout.placement.get(&layout_key);
                    (
                        fid.map(|f| folder_path(&w.layout.folders, f)).unwrap_or_default(),
                        w.layout.priority.get(&layout_key).copied().unwrap_or(0),
                        fid.and_then(|f| inherited_cwd(&w.layout.folders, f)),
                        sorted_tags(&w.layout, &layout_key),
                        w.layout.suspended.contains(&layout_key),
                        w.layout.status.get(&layout_key).cloned().unwrap_or_default(),
                    )
                }
                None => (String::new(), 0, None, Vec::new(), false, String::new()),
            };

            if let Some(w) = owner {
                in_workspace.entry(w.id.clone()).or_default().push(TreeSession {
                    layout_key: layout_key.clone(),
                    created_at: s.created_at,
                    key: format!("{machine}/{}", s.id),
                    archived: s.archived,
                });
            }

            let (rank, state, note) = if input.offline {
                (3, "idle".to_string(), String::new())
            } else {
                rank_of(s)
            };
            let note_of = || owner.and_then(|w| w.layout.notes.as_ref()).and_then(|notes| notes.get(&layout_key));
            rows.push(Row {
                key: format!("{machine}/{}", s.id),
                machine: machine.to_string(),
                runtime_source: input.runtime_source.cloned(),
                runtime_host:match &s.liveness {texo_proto::Liveness::Hosted{admission,..}=>admission.clone(),_=>None},
                session: s.id.to_string(),
                parent: s.parent.as_ref().map(|p| if p.as_str().contains('/') { p.to_string() } else { format!("{machine}/{p}") }),
                name: s.display_name().to_string(),
                renamed: s.renamed,
                state,
                note,
                user_note: note_of().map(|n| n.text.clone()).unwrap_or_default(),
                user_note_at: note_of().and_then(|n| n.at),
                folder,
                workspace: owner.map(|w| w.id.clone()).unwrap_or_default(),
                priority,
                status,
                rank,
                archived: s.archived,
                has_transcript: s.agent.as_ref().is_some_and(|a| !matches!(
                    a.tool,
                    texo_proto::AgentTool::OpenCode
                        | texo_proto::AgentTool::Antigravity
                        | texo_proto::AgentTool::Kimi
                        | texo_proto::AgentTool::Grok
                        | texo_proto::AgentTool::MiniMax
                        | texo_proto::AgentTool::DeepSeekTui
                )),
                cwd: match &s.kind {
                    texo_proto::SessionKind::Terminal { cwd, .. } => {
                        cwd.display().to_string()
                    }
                    texo_proto::SessionKind::AgentStream { cwd, .. } => {
                        cwd.display().to_string()
                    }
                    texo_proto::SessionKind::File { path } => path.display().to_string(),
                    _ => cwd_from_tree.unwrap_or_default(),
                },
                kind: s.kind.tag().to_string(),
                icon: icon_key(has_icon, &layout_key, &url_of(s)),
                url: url_of(s),
                on_host: matches!(&s.kind, texo_proto::SessionKind::Web { on_host: true, .. }),
                web_binding_generation:match &s.kind {texo_proto::SessionKind::Web {binding_generation,..}=>Some(*binding_generation),_=>None},
                program: brand_program(s),
                dialect: dialect_of(s),
                sub: sub_of(s),
                tags,
                suspended,
                created: s.created_at,
                profile: match &s.kind {
                    texo_proto::SessionKind::Web { profile, .. } => {
                        profile.clone().unwrap_or_default()
                    }
                    _ => String::new(),
                },
                host_dead: is_dead(s),
                is_shell: s.is_shell_session(),
                shell_input_ready: !input.offline && !is_dead(s) && s.shell_input_ready(),
                program_records: s.program_records.iter().map(ProgramRecordView::from).collect(),
                shell_commands: s.shell_commands.clone(),
                host_identity: match &s.liveness {
                    texo_proto::Liveness::Hosted { socket, pid, .. } => format!("{}#{}", socket.display(), pid),
                    _ => String::new(),
                },
                restorable: !input.offline && !s.archived && is_dead(s) && s.agent.is_some(),
                page: match &s.kind {
                    texo_proto::SessionKind::Page { page } => page.clone(),
                    _ => String::new(),
                },
                touched: s.touched.len(),
                stale_host: !input.offline && host_is_stale(s, input.core_build),
                offline: input.offline,
                progress: s.program_records.first().and_then(|r| r.terminal_progress()).or(s.progress).filter(|_| !s.archived && !input.offline).map(ProgressView::of),
            });
        }
    }

    sort_rows(&mut rows);

    let mut trees: Vec<Tree> = ws
        .list
        .iter()
        .map(|w| build_tree(w, in_workspace.get(&w.id).map(Vec::as_slice).unwrap_or(&[])))
        .collect();

    for tree in &mut trees { nest_sessions(&mut tree.nodes, &rows); }
    View { workspaces: workspaces_out, rows, trees, archived_truncated: false }
}

fn sort_rows(rows: &mut [Row]) {
    rows.sort_by(|a, b| {
        a.rank
            .cmp(&b.rank)
            .then(b.priority.cmp(&a.priority))
            .then(a.name.cmp(&b.name))
    });
}

///
#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct ServeLayout {
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub workspaces: Vec<WorkspaceRow>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub trees: Vec<Tree>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    pub rows: BTreeMap<String, RowLayout>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct RowLayout {
    #[serde(skip_serializing_if = "String::is_empty")]
    pub workspace: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub folder: String,
    #[serde(skip_serializing_if = "is_zero")]
    pub priority: i64,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub tags: Vec<String>,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub status: String,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub suspended: bool,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub icon: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub user_note: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub user_note_at: Option<f64>,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub cwd: String,
}

impl ServeLayout {
    pub fn from_view(value: serde_json::Value) -> serde_json::Result<Self> {
        #[derive(Deserialize, Default)]
        #[serde(default)]
        struct Incoming {
            workspaces: Vec<WorkspaceRow>,
            trees: Vec<Tree>,
            rows: Vec<IncomingRow>,
        }
        #[derive(Deserialize, Default)]
        #[serde(default)]
        struct IncomingRow {
            key: String,
            kind: String,
            archived: bool,
            workspace: String,
            folder: String,
            priority: i64,
            tags: Vec<String>,
            status: String,
            suspended: bool,
            icon: String,
            user_note: String,
            user_note_at: Option<f64>,
            cwd: String,
        }
        let incoming: Incoming = serde_json::from_value(value)?;
        let archived: HashSet<&str> = incoming.rows.iter().filter(|r| r.archived).map(|r| r.key.as_str()).collect();
        let trees = incoming
            .trees
            .iter()
            .map(|tree| Tree {
                workspace: tree.workspace.clone(),
                nodes: tree
                    .nodes
                    .iter()
                    .filter(|n| n.kind != "session" || !archived.contains(n.id.as_str()))
                    .cloned()
                    .collect(),
            })
            .collect();
        let rows = incoming
            .rows
            .iter()
            .filter(|r| !r.archived && !r.key.is_empty())
            .map(|r| {
                let own_cwd = matches!(r.kind.as_str(), "terminal" | "agent_stream" | "file");
                (r.key.clone(), RowLayout {
                    workspace: r.workspace.clone(),
                    folder: r.folder.clone(),
                    priority: r.priority,
                    tags: r.tags.clone(),
                    status: r.status.clone(),
                    suspended: r.suspended,
                    icon: r.icon.clone(),
                    user_note: r.user_note.clone(),
                    user_note_at: r.user_note_at,
                    cwd: if own_cwd { String::new() } else { r.cwd.clone() },
                })
            })
            .collect();
        Ok(Self { workspaces: incoming.workspaces, trees, rows })
    }

    pub fn apply(&self, mut view: View) -> View {
        for row in &mut view.rows {
            let Some(cell) = self.rows.get(&row.key) else { continue };
            row.workspace = cell.workspace.clone();
            row.folder = cell.folder.clone();
            row.priority = cell.priority;
            row.tags = cell.tags.clone();
            row.status = cell.status.clone();
            row.suspended = cell.suspended;
            row.icon = cell.icon.clone();
            row.user_note = cell.user_note.clone();
            row.user_note_at = cell.user_note_at;
            if row.cwd.is_empty() {
                row.cwd = cell.cwd.clone();
            }
        }
        sort_rows(&mut view.rows);
        let present: HashSet<&str> = view.rows.iter().map(|r| r.key.as_str()).collect();
        let trees = self.trees.iter().map(|tree| prune_tree(tree, &present)).collect();
        view.workspaces = self.workspaces.clone();
        view.trees = trees;
        view
    }
}

fn prune_tree(tree: &Tree, present: &HashSet<&str>) -> Tree {
    if tree.nodes.iter().all(|n| n.kind != "session" || present.contains(n.id.as_str())) {
        return tree.clone();
    }
    let mut nodes = tree.nodes.clone();
    let mut gone = vec![false; nodes.len()];
    let mut folders: Vec<usize> = Vec::new();
    for index in 0..nodes.len() {
        while folders.last().is_some_and(|&f| nodes[f].depth >= nodes[index].depth) {
            folders.pop();
        }
        if nodes[index].kind == "folder" {
            folders.push(index);
        } else if nodes[index].kind == "session" && !present.contains(nodes[index].id.as_str()) {
            gone[index] = true;
            for &folder in &folders {
                nodes[folder].count = nodes[folder].count.saturating_sub(1);
            }
        }
    }
    let mut keep = gone.iter().map(|g| !g);
    nodes.retain(|_| keep.next().unwrap_or(true));
    Tree { workspace: tree.workspace.clone(), nodes }
}

fn nest_sessions(nodes: &mut Vec<TreeNode>, rows: &[Row]) {
    let by_key: HashMap<_, _> = rows.iter().map(|r| (r.key.as_str(), r)).collect();
    let present: HashSet<_> = nodes.iter().filter(|n| n.kind == "session").map(|n| n.id.as_str()).collect();
    let mut links = HashMap::<String, String>::new();
    for node in nodes.iter().filter(|n| n.kind == "session") {
        let Some(row) = by_key.get(node.id.as_str()) else { continue; };
        let Some(parent) = row.parent.as_ref().filter(|p| present.contains(p.as_str())) else { continue; };
        let Some(owner) = by_key.get(parent.as_str()) else { continue; };
        if row.archived || owner.archived || !(owner.kind == "agent_stream" || owner.has_transcript) { continue; }
        let mut seen = HashSet::from([row.key.as_str()]);
        let mut cursor = Some(parent.as_str());
        let mut cycle = false;
        while let Some(id) = cursor {
            if !seen.insert(id) { cycle = true; break; }
            cursor = by_key.get(id).and_then(|r| r.parent.as_deref());
        }
        if !cycle { links.insert(row.key.clone(), parent.clone()); }
    }
    let mut children: HashMap<&str, Vec<&TreeNode>> = HashMap::new();
    for node in nodes.iter() { if let Some(parent) = links.get(&node.id) { children.entry(parent).or_default().push(node); } }
    fn emit(node: &TreeNode, depth: u8, children: &HashMap<&str, Vec<&TreeNode>>, out: &mut Vec<TreeNode>) {
        let mut node = node.clone(); node.depth = depth;
        out.push(node.clone());
        for child in children.get(node.id.as_str()).into_iter().flatten() { emit(child, depth.saturating_add(1), children, out); }
    }
    let mut result = Vec::with_capacity(nodes.len());
    for node in nodes.iter().filter(|n| !links.contains_key(&n.id)) { emit(node, node.depth, &children, &mut result); }
    *nodes = result;
}

///
///
///
///
pub fn to_vec_within(mut view: View, budget: usize) -> serde_json::Result<Vec<u8>> {
    let body = serde_json::to_vec(&view)?;
    if body.len() <= budget {
        return Ok(body);
    }
    let mut cost: HashMap<String, usize> = HashMap::new();
    let mut archived: Vec<(u64, String)> = Vec::new();
    for row in view.rows.iter().filter(|r| r.archived) {
        cost.insert(row.key.clone(), serde_json::to_vec(row)?.len() + 1);
        archived.push((row.created, row.key.clone()));
    }
    for tree in &view.trees {
        for node in tree.nodes.iter().filter(|n| n.kind == "session") {
            if let Some(c) = cost.get_mut(&node.id) {
                *c += serde_json::to_vec(node)?.len() + 1;
            }
        }
    }
    archived.sort();
    let marker = r#","archived_truncated":true"#.len();
    let mut size = body.len() + marker;
    let mut dropped: HashSet<String> = HashSet::new();
    let mut next = archived.into_iter();
    loop {
        while size > budget {
            let Some((_, key)) = next.next() else { break };
            size = size.saturating_sub(cost[&key]);
            dropped.insert(key);
        }
        view.rows.retain(|r| !dropped.contains(&r.key));
        for tree in &mut view.trees {
            tree.nodes.retain(|n| n.kind != "session" || !dropped.contains(&n.id));
        }
        view.archived_truncated = true;
        let body = serde_json::to_vec(&view)?;
        if body.len() <= budget || dropped.len() == cost.len() {
            return Ok(body);
        }
        size = body.len();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn progress_goes_out_with_its_sentence_already_written() {
        use texo_proto::model::{ProgressState, TerminalProgress};
        let view = |state, percent| serde_json::to_value(ProgressView::of(TerminalProgress { state, percent })).unwrap();
        assert_eq!(view(ProgressState::Normal, Some(42)), serde_json::json!({"state": "normal", "percent": 42, "label": "进度 42%"}));
        assert_eq!(view(ProgressState::Indeterminate, None), serde_json::json!({"state": "indeterminate", "label": "进行中（未报百分比）"}));
        assert_eq!(view(ProgressState::Error, Some(7))["label"], "出错，停在 7%");
        assert_eq!(view(ProgressState::Error, None)["label"], "出错");
        assert_eq!(view(ProgressState::Paused, Some(70))["label"], "已暂停，停在 70%");
        assert_eq!(view(ProgressState::Paused, None)["label"], "已暂停");
    }

    #[test]
    fn a_folder_path_walks_up_to_the_root() {
        let folders = vec![
            Folder { id: "a".into(), name: "工作".into(), parent: None, cwd: Some("/w".into()), web_profile: None, remote_cwds: None, order: 0, collapsed: false },
            Folder { id: "b".into(), name: "coai".into(), parent: Some("a".into()), cwd: None, web_profile: None, remote_cwds: None, order: 0, collapsed: false },
        ];
        assert_eq!(folder_path(&folders, "b"), "工作/coai");
        assert_eq!(inherited_cwd(&folders, "b").as_deref(), Some("/w"));
    }

    #[test]
    fn cwds_are_keyed_by_machine_and_blank_means_unbound() {
        let w: Workspace = serde_json::from_value(serde_json::json!({
            "id": "w", "name": "proton", "cwd": "/Users/me/p",
            "remoteCwds": {"core": "/root/p", "dev": ""},
        }))
        .unwrap();
        let got = cwds_by_machine(&w.cwd, &w.remote_cwds);
        assert_eq!(got.get("local").map(String::as_str), Some("/Users/me/p"));
        assert_eq!(got.get("core").map(String::as_str), Some("/root/p"));
        assert!(!got.contains_key("dev"));

        let bare: Workspace = serde_json::from_value(serde_json::json!({
            "id": "w", "cwd": "", "remoteCwds": null,
        }))
        .unwrap();
        assert!(cwds_by_machine(&bare.cwd, &bare.remote_cwds).is_empty());
    }

    fn folder(id: &str, name: &str, parent: Option<&str>, order: i64) -> Folder {
        Folder {
            id: id.into(),
            name: name.into(),
            parent: parent.map(str::to_string),
            cwd: None,
            web_profile: None,
            remote_cwds: None,
            order,
            collapsed: false,
        }
    }

    fn session(key: &str, created_at: u64) -> TreeSession {
        TreeSession {
            layout_key: key.into(),
            created_at,
            key: format!("local/{key}"),
            archived: false,
        }
    }

    fn workspace(layout: Layout) -> Workspace {
        Workspace { id: "w".into(), name: "w".into(), members: vec![], layout, web_profile: None, cwd: None, remote_cwds: None }
    }

    ///
    fn parsed(kind: serde_json::Value, foreground: Option<&str>) -> Session {
        let mut v = serde_json::json!({
            "id": "a3f9k2", "title": "t", "created_at": 1,
            "state": "idle", "liveness": "restorable",
        });
        for (k, val) in kind.as_object().unwrap() {
            v[k] = val.clone();
        }
        if let Some(program) = foreground {
            v["foreground"] = serde_json::Value::String(program.into());
        }
        serde_json::from_value(v).expect("测试造的会话该解得开")
    }

    fn parsed_with_agent(kind: serde_json::Value, tool: &str) -> Session {
        let mut v = serde_json::json!({
            "id": "a3f9k2", "title": "t", "created_at": 1,
            "state": "idle", "liveness": "restorable",
            "agent": { "tool": tool, "id": "s-1", "cwd": "/w" },
        });
        for (k, val) in kind.as_object().unwrap() {
            v[k] = val.clone();
        }
        serde_json::from_value(v).expect("测试造的会话该解得开")
    }

    #[test]
    fn scheduled_work_has_idle_priority_without_requesting_attention() {
        let mut s = parsed(serde_json::json!({"kind": "terminal", "command": [], "cwd": "/w"}), None);
        let idle_rank = rank_of(&s).0;
        s.state = texo_proto::SessionState::Scheduled { next_at_ms: None, interval_seconds: None };
        let (rank, state, note) = rank_of(&s);
        assert_eq!(rank, idle_rank);
        assert_eq!(state, "scheduled");
        assert!(note.contains("定时唤醒") && !note.contains("在等你"));
        s.state = texo_proto::SessionState::Waiting { why: None };
        assert!(rank_of(&s).0 < rank);
    }

    #[test]
    fn brand_program_follows_the_desktop_rule() {
        use serde_json::json;
        let claude_tui = parsed(json!({"kind": "terminal", "command": ["claude"], "cwd": "/w"}), Some("claude"));
        assert_eq!(brand_program(&claude_tui), "claude");
        assert_eq!(dialect_of(&claude_tui), "");
        let zsh = parsed(json!({"kind": "terminal", "command": [], "cwd": "/w"}), None);
        assert_eq!(brand_program(&zsh), "");
        for (sub, brand) in [("claude-app", "claude"), ("codex-app", "codex"), ("opencode-app", "opencode"), ("deepseek-app", "deepseek"), ("kimi-app", "kimi"), ("minimax-app", "minimax"), ("grok-app", "grok"), ("antigravity-app", "antigravity"), ("agent", "coai")] {
            let s = parsed(json!({"kind": "agent_stream", "command": ["/Users/me/.texo/bin/texo", sub], "cwd": "/w"}), None);
            assert_eq!(brand_program(&s), brand, "{sub}");
            assert_eq!(dialect_of(&s), "panel", "{sub}");
        }
        let tmux = parsed(json!({"kind": "agent_stream", "command": ["/Users/me/.texo/bin/texo", "claude-tmux-app"], "cwd": "/w"}), None);
        assert_eq!((brand_program(&tmux).as_str(), dialect_of(&tmux).as_str()), ("claude", "panel"));
        assert_eq!(sub_of(&tmux), "claude-tmux-app");
        let panel = parsed(json!({"kind": "agent_stream", "command": ["/Users/me/.texo/bin/texo", "claude-app"], "cwd": "/w"}), None);
        assert_eq!(sub_of(&panel), "claude-app");
        assert_eq!(sub_of(&claude_tui), "");
        let agent = parsed(json!({"kind": "agent_stream", "command": ["/Applications/Texo.app/Contents/MacOS/texo-agent", "--stdio"], "cwd": "/w"}), None);
        assert_eq!((brand_program(&agent).as_str(), dialect_of(&agent).as_str()), ("texo-agent", "panel"));
        let cli = parsed(json!({"kind": "agent_stream", "command": ["texo-agent", "--prompt", "hi"], "cwd": "/w"}), None);
        assert_eq!(dialect_of(&cli), "");
        let raw = parsed(json!({"kind": "agent_stream", "command": ["claude", "-p", "--output-format", "stream-json"], "cwd": "/w"}), None);
        assert_eq!(brand_program(&raw), "claude");
        assert_eq!(dialect_of(&raw), "claude_stream");
        let driver = parsed_with_agent(
            json!({"kind": "agent_stream", "command": ["/w/.work-state/schedules/x/launcher.py", "--stdio", "--prompt", "hi"], "cwd": "/w"}),
            "codex",
        );
        assert_eq!(brand_program(&driver), "codex");
        let reported_panel = parsed_with_agent(json!({"kind": "agent_stream", "command": ["/x/texo", "claude-app"], "cwd": "/w"}), "codex");
        assert_eq!(brand_program(&reported_panel), "claude");
        let reported_tui = parsed_with_agent(json!({"kind": "terminal", "command": ["zsh"], "cwd": "/w"}), "codex");
        assert_eq!(brand_program(&reported_tui), "");
        for (command, fg, expected) in [
            (vec!["claude", "--dangerously-skip-permissions"], Some("2.1.339"), "claude"),
            (vec!["codex"], Some("node"), "codex"),
            (vec!["kimi"], Some("Python"), "kimi"),
            (vec!["claude"], Some("zsh"), "claude"),
            (vec![], Some("claude"), "claude"),
            (vec!["/bin/zsh", "-l"], Some("mcode"), "minimax"),
            (vec!["/bin/zsh", "-l"], Some("dsh-tui"), "deepseek"),
            (vec!["/bin/zsh", "-l"], Some("agy"), "antigravity"),
            (vec!["/bin/zsh", "-l"], Some("zsh"), "zsh"),
            (vec!["/bin/zsh", "-l"], Some("Python"), "Python"),
        ] {
            let s = parsed(json!({"kind": "terminal", "command": command, "cwd": "/w"}), fg);
            assert_eq!(brand_program(&s), expected);
        }
    }

    #[test]
    fn status_comes_through_and_an_old_layout_still_parses() {
        let layout: Layout =
            serde_json::from_str(r#"{"status":{"a3f9k2":"waiting","F1":"done"}}"#).unwrap();
        assert_eq!(layout.status.get("a3f9k2").map(String::as_str), Some("waiting"));
        assert_eq!(layout.status.get("F1").map(String::as_str), Some("done"));
        let old: Layout = serde_json::from_str(r#"{"folders":[]}"#).unwrap();
        assert!(old.status.is_empty());
        let ahead: Layout = serde_json::from_str(r#"{"status":{"a":"blocked"}}"#).unwrap();
        assert_eq!(ahead.status.get("a").map(String::as_str), Some("blocked"));
    }

    #[test]
    fn tags_come_out_of_the_layout_sorted_and_deduped() {
        let layout: Layout = serde_json::from_str(r#"{"tags":{"a3f9k2":["复盘","复盘","上线"]}}"#).unwrap();
        let mut tags = layout.tags.get("a3f9k2").cloned().unwrap();
        tags.sort();
        tags.dedup();
        assert_eq!(tags, vec!["上线", "复盘"]);
        let old: Layout = serde_json::from_str(r#"{"folders":[]}"#).unwrap();
        assert!(old.tags.is_empty());
    }

    #[test]
    fn icon_keys_match_what_the_desktop_writes() {
        assert_eq!(site_key("https://account.aliyun.cn/x").as_deref(), Some("account.aliyun.cn"));
        assert_eq!(site_key("http://192.0.2.48:8091/job").as_deref(), Some("192.0.2.48_8091"));
        assert_eq!(site_key("https://admin@example.com/").as_deref(), Some("example.com"));
        assert_eq!(site_key("about:blank"), None);
        assert_eq!(sanitize("Example.COM:8080"), "example.com_8080");
    }

    #[test]
    fn a_very_long_key_gets_a_hash_so_two_of_them_do_not_collide() {
        let a = sanitize(&format!("{}a.example.com", "x".repeat(60)));
        let b = sanitize(&format!("{}b.example.com", "x".repeat(60)));
        assert_ne!(a, b);
        assert!(a.len() < 70);
        assert!(a.starts_with(&"x".repeat(48)));
    }

    #[test]
    fn folders_come_before_unranked_sessions_in_the_same_container() {
        let layout = Layout {
            folders: vec![folder("f1", "B 文件夹", None, 1), folder("f0", "A 文件夹", None, 0)],
            ..Default::default()
        };
        let tree = build_tree(&workspace(layout), &[session("s1", 100)]);
        let order: Vec<&str> = tree.nodes.iter().map(|n| n.id.as_str()).collect();
        assert_eq!(order, vec!["f0", "f1", "local/s1"]);
    }

    #[test]
    fn a_merged_container_puts_them_on_one_axis() {
        let mut merged = std::collections::HashSet::new();
        merged.insert(String::new()); // Root level
        let layout = Layout {
            folders: vec![folder("f", "文件夹", None, 1)],
            order: HashMap::from([("s1".to_string(), 0i64), ("s2".to_string(), 2)]),
            merged_containers: merged,
            ..Default::default()
        };
        let tree = build_tree(&workspace(layout), &[session("s1", 100), session("s2", 200)]);
        let order: Vec<&str> = tree.nodes.iter().map(|n| n.id.as_str()).collect();
        assert_eq!(order, vec!["local/s1", "f", "local/s2"]);
    }

    #[test]
    fn temporary_sessions_sink_below_everything_else_at_the_root() {
        let layout = Layout {
            folders: vec![folder("f", "文件夹", None, 0)],
            placement: HashMap::from([("s3".to_string(), "f".to_string())]),
            temporary: std::collections::HashSet::from(["s1".to_string(), "s3".to_string()]),
            ..Default::default()
        };
        let tree = build_tree(&workspace(layout), &[session("s1", 1), session("s2", 2), session("s3", 3)]);
        let shape: Vec<(&str, bool)> = tree.nodes.iter().map(|n| (n.id.as_str(), n.temporary)).collect();
        assert_eq!(shape, vec![("f", false), ("local/s3", false), ("local/s2", false), ("local/s1", true)]);
        let json = serde_json::to_value(&tree.nodes[2]).unwrap();
        assert!(json.get("temporary").is_none(), "不在临时区的不发这个键");
    }

    #[test]
    fn sessions_nest_and_the_folder_counts_its_whole_subtree() {
        let layout = Layout {
            folders: vec![folder("top", "外", None, 0), folder("in", "里", Some("top"), 0)],
            placement: HashMap::from([
                ("s1".to_string(), "top".to_string()),
                ("s2".to_string(), "in".to_string()),
            ]),
            ..Default::default()
        };
        let tree = build_tree(&workspace(layout), &[session("s1", 1), session("s2", 2)]);
        let shape: Vec<(&str, u8)> =
            tree.nodes.iter().map(|n| (n.id.as_str(), n.depth)).collect();
        assert_eq!(shape, vec![("top", 0), ("in", 1), ("local/s2", 2), ("local/s1", 1)]);
        assert_eq!(tree.nodes[0].count, 2);
        assert_eq!(tree.nodes[1].count, 1);
    }

    #[test]
    fn a_session_in_a_folder_that_is_gone_comes_back_to_the_root() {
        let layout = Layout {
            placement: HashMap::from([("s1".to_string(), "没了".to_string())]),
            ..Default::default()
        };
        let tree = build_tree(&workspace(layout), &[session("s1", 1)]);
        assert_eq!(tree.nodes.len(), 1);
        assert_eq!(tree.nodes[0].depth, 0);
    }

    #[test]
    fn an_archived_session_shows_but_does_not_count() {
        let layout = Layout {
            folders: vec![folder("f", "文件夹", None, 0)],
            placement: HashMap::from([
                ("s1".to_string(), "f".to_string()),
                ("s2".to_string(), "f".to_string()),
            ]),
            ..Default::default()
        };
        let mut archived = session("s2", 2);
        archived.archived = true;
        let tree = build_tree(&workspace(layout), &[session("s1", 1), archived]);
        assert_eq!(tree.nodes.len(), 3);
        assert_eq!(tree.nodes[0].count, 1);
    }

    #[test]
    fn an_unreachable_folder_is_rescued_to_the_end() {
        let layout = Layout {
            folders: vec![folder("孤儿", "孤儿", Some("不存在"), 0), folder("正常", "正常", None, 0)],
            ..Default::default()
        };
        let tree = build_tree(&workspace(layout), &[]);
        let order: Vec<&str> = tree.nodes.iter().map(|n| n.id.as_str()).collect();
        assert_eq!(order, vec!["正常", "孤儿"]);
    }

    #[test]
    fn a_cycle_in_the_folders_does_not_hang_the_tree() {
        let layout = Layout {
            folders: vec![folder("a", "a", Some("b"), 0), folder("b", "b", Some("a"), 0)],
            ..Default::default()
        };
        let tree = build_tree(&workspace(layout), &[]);
        assert_eq!(tree.nodes.len(), 2);
    }

    #[test]
    fn a_cycle_in_the_file_does_not_hang_us() {
        let folders = vec![
            Folder { id: "a".into(), name: "a".into(), parent: Some("b".into()), cwd: None, web_profile: None, remote_cwds: None, order: 0, collapsed: false },
            Folder { id: "b".into(), name: "b".into(), parent: Some("a".into()), cwd: None, web_profile: None, remote_cwds: None, order: 0, collapsed: false },
        ];
        assert!(folder_path(&folders, "a").len() < 200);
        assert_eq!(inherited_cwd(&folders, "a"), None);
    }


    fn hosted(id: &str, created: u64, host_build: Option<&str>) -> Session {
        let mut v = serde_json::json!({
            "id": id, "title": id, "created_at": created, "kind": "terminal",
            "command": ["zsh"], "cwd": "/w", "state": "idle",
            "liveness": "hosted", "socket": "/tmp/h.sock", "pid": 7,
        });
        if let Some(build) = host_build {
            v["host_build"] = build.into();
        }
        serde_json::from_value(v).unwrap()
    }

    fn one_machine<'a>(machine: &'a str, sessions: &'a [Session], core_build: Option<&'a str>, offline: bool) -> MachineSessions<'a> {
        MachineSessions { machine, sessions: sessions.iter().collect(), runtime_source: None, core_build, offline }
    }

    #[test]
    fn stale_host_compares_against_the_given_core_build() {
        let old = hosted("a", 1, Some("aaa"));
        let legacy = hosted("b", 2, None);
        assert!(host_is_stale(&old, Some("bbb")));
        assert!(!host_is_stale(&old, Some("aaa")));
        assert!(host_is_stale(&legacy, Some("bbb")), "没有 host_build 的旧版 host 最该标");
        assert!(!host_is_stale(&legacy, None));
        assert!(!host_is_stale(&old, None));
        assert!(!host_is_stale(&old, Some("unknown")));
    }

    #[test]
    fn icons_come_from_the_callback_tab_first_then_site() {
        let web: Session = serde_json::from_value(serde_json::json!({
            "id": "w1", "title": "t", "created_at": 1, "kind": "web",
            "url": "https://Example.com/x", "state": "idle", "liveness": "restorable",
        }))
        .unwrap();
        let list = [web];
        let machines = [one_machine("dev", &list, None, false)];
        let site = build(&machines, &LayoutView::default(), &|name| name == "example.com");
        assert_eq!(site.rows[0].icon, "example.com");
        let tab = build(&machines, &LayoutView::default(), &|name| name == "tab-dev_w1" || name == "example.com");
        assert_eq!(tab.rows[0].icon, "tab-dev_w1");
        let none = build(&machines, &LayoutView::default(), &|_| false);
        assert_eq!(none.rows[0].icon, "");
    }

    #[test]
    fn offline_rows_are_idle_snapshots() {
        let mut waiting = hosted("a", 1, Some("old"));
        waiting.state = texo_proto::SessionState::Waiting { why: Some("批权限".into()) };
        waiting.liveness = texo_proto::Liveness::Restorable;
        waiting.agent = serde_json::from_value(serde_json::json!({"tool": "claude", "id": "x", "cwd": "/w"})).unwrap();
        let list = [waiting];
        let view = build(&[one_machine("core", &list, Some("new"), true)], &LayoutView::default(), &|_| false);
        let row = &view.rows[0];
        assert_eq!((row.rank, row.state.as_str(), row.note.as_str()), (3, "idle", ""));
        assert!(row.offline && !row.restorable && !row.stale_host);
        let live = build(&[one_machine("core", &list, Some("new"), false)], &LayoutView::default(), &|_| false);
        assert!(live.rows[0].restorable);
        let json = serde_json::to_value(&live.rows[0]).unwrap();
        assert!(json.get("offline").is_none(), "问得到的机器不发这个键");
    }

    #[test]
    fn the_size_cap_drops_the_oldest_archived_rows_first() {
        let mut sessions = Vec::new();
        for i in 0..400u64 {
            let mut s = hosted(&format!("arch{i:04}"), 1_000 + i, None);
            s.archived = true;
            s.title = format!("归档会话 {i} {}", "x".repeat(200));
            sessions.push(s);
        }
        for i in 0..5u64 {
            sessions.push(hosted(&format!("live{i}"), 10 + i, None));
        }
        let members: Vec<String> = sessions.iter().map(|s| s.id.to_string()).collect();
        let layout = LayoutView::from_value(serde_json::json!({
            "currentID": "w", "list": [{"id": "w", "name": "w", "members": members, "layout": {}}],
        }));
        let machines = [one_machine("local", &sessions, None, false)];
        let full = serde_json::to_vec(&build(&machines, &layout, &|_| false)).unwrap();
        let unchanged = to_vec_within(build(&machines, &layout, &|_| false), full.len()).unwrap();
        assert_eq!(unchanged, full, "装得下就原样");

        let budget = full.len() / 2;
        let capped = to_vec_within(build(&machines, &layout, &|_| false), budget).unwrap();
        assert!(capped.len() <= budget, "{} > {budget}", capped.len());
        let v: serde_json::Value = serde_json::from_slice(&capped).unwrap();
        assert_eq!(v["archived_truncated"], true);
        let rows = v["rows"].as_array().unwrap();
        let live = rows.iter().filter(|r| r.get("archived").is_none()).count();
        assert_eq!(live, 5, "没归档的一条都不能丢");
        let oldest_kept = rows.iter().filter(|r| r["archived"] == true).map(|r| r["created"].as_u64().unwrap()).min().unwrap();
        assert!(!rows.iter().any(|r| r["session"] == "arch0000"), "最旧的先丢");
        assert!(oldest_kept > 1_000);
        let keys: HashSet<&str> = rows.iter().map(|r| r["key"].as_str().unwrap()).collect();
        for node in v["trees"][0]["nodes"].as_array().unwrap() {
            assert!(keys.contains(node["id"].as_str().unwrap()), "树里不能留下指向空气的格子");
        }
    }
}
