//!

use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::id::SessionId;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum SessionKind {
    Terminal {
        command: Vec<String>,
        ///
        cwd: PathBuf,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        env: Vec<(String, String)>,
        ///
        ///
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        login: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        tmux: bool,
    },
    ///
    Web {
        url: String,
        ///
        ///
        #[serde(default, skip_serializing_if = "Option::is_none")]
        profile: Option<String>,
        /// Only an explicit machine selection binds rendering to this broker's machine.
        /// Missing in older records means each client opens the URL locally.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        on_host: bool,
        /// Owning broker increments on profile/host binding or archive lifecycle
        /// changes. A→B→A is a new source even when no client observed B.
        #[serde(default, skip_serializing_if = "is_zero")]
        binding_generation: u64,
        /// Original browser metadata CAS, including native direct edits and ABA.
        #[serde(default, skip_serializing_if = "is_zero")]
        metadata_revision:u64,
    },
    File { path: PathBuf },
    ///
    ///
    ///
    ///
    Page { page: String },
    ///
    ///
    ///
    ///
    ///
    ///
    AgentStream {
        command: Vec<String>,
        cwd: PathBuf,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        env: Vec<(String, String)>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        login: bool,
    },
}

fn is_zero(value: &u64) -> bool { *value == 0 }

impl SessionKind {
    pub fn tag(&self) -> &'static str {
        match self {
            Self::Terminal { .. } => "terminal",
            Self::Web { .. } => "web",
            Self::File { .. } => "file",
            Self::Page { .. } => "page",
            Self::AgentStream { .. } => "agent_stream",
        }
    }

    ///
    pub fn needs_host(&self) -> bool {
        matches!(self, Self::Terminal { .. } | Self::AgentStream { .. })
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AgentTool {
    Claude,
    Codex,
    OpenCode,
    Antigravity,
    Kimi,
    Grok,
    MiniMax,
    DeepSeekTui,
    ///
    ///
    Unknown(String),
}

impl Serialize for AgentTool {
    fn serialize<S: serde::Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_str(self.as_str())
    }
}

impl<'de> Deserialize<'de> for AgentTool {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        let raw = String::deserialize(d)?;
        Ok(Self::parse(&raw).unwrap_or(Self::Unknown(raw)))
    }
}

impl AgentTool {
    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "claude" => Some(Self::Claude),
            "codex" => Some(Self::Codex),
            "opencode" => Some(Self::OpenCode),
            "antigravity" => Some(Self::Antigravity),
            "kimi" => Some(Self::Kimi),
            "grok" => Some(Self::Grok),
            "minimax" => Some(Self::MiniMax),
            "deepseek-tui" => Some(Self::DeepSeekTui),
            _ => None,
        }
    }

    pub fn as_str(&self) -> &str {
        match self {
            Self::Claude => "claude",
            Self::Codex => "codex",
            Self::OpenCode => "opencode",
            Self::Antigravity => "antigravity",
            Self::Kimi => "kimi",
            Self::Grok => "grok",
            Self::MiniMax => "minimax",
            Self::DeepSeekTui => "deepseek-tui",
            Self::Unknown(raw) => raw,
        }
    }

    ///
    /// `opencode --session <id>`, `agy --conversation <id>`, `kimi --session <id>`,
    /// `grok --resume <id>`, `mcode --resume <id>`, `dsh-tui --resume <id>`.
    ///
    pub fn resume_argv(&self, id: &str) -> Option<Vec<String>> {
        match self {
            Self::Claude => Some(vec!["claude".into(), "--resume".into(), id.into()]),
            Self::Codex => Some(vec!["codex".into(), "resume".into(), id.into()]),
            Self::OpenCode => Some(vec!["opencode".into(), "--session".into(), id.into()]),
            Self::Antigravity => Some(vec!["agy".into(), "--conversation".into(), id.into()]),
            Self::Kimi => Some(vec!["kimi".into(), "--session".into(), id.into()]),
            Self::Grok => Some(vec!["grok".into(), "--resume".into(), id.into()]),
            Self::MiniMax => Some(vec!["mcode".into(), "--resume".into(), id.into()]),
            Self::DeepSeekTui => Some(vec!["dsh-tui".into(), "--resume".into(), id.into()]),
            Self::Unknown(_) => None,
        }
    }
}

///
///
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentSession {
    pub tool: AgentTool,
    pub id: String,
    ///
    pub cwd: PathBuf,
}

impl AgentSession {
    ///
    ///
    ///
    ///
    ///
    pub fn restore_argv(&self, shell: &str) -> Option<Vec<String>> {
        let resume = self
            .tool
            .resume_argv(&self.id)?
            .iter()
            .map(|a| sh_quote(a))
            .collect::<Vec<_>>()
            .join(" ");
        let note = format!(
            "printf '\\n[texo] {} exited (resume %s). Output is shown above. Returning to shell.\\n' {}",
            self.tool.as_str(),
            sh_quote(&self.id),
        );
        Some(vec![
            shell.to_string(),
            "-l".into(),
            "-i".into(),
            "-c".into(),
            format!("{resume}; {note}; exec {} -l", sh_quote(shell)),
        ])
    }
}

///
pub const MAX_AGENT_ID: usize = 128;

pub fn valid_agent_id(raw: &str) -> bool {
    !raw.is_empty()
        && raw.len() <= MAX_AGENT_ID
        && raw
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '_' | '.'))
}

///
///
pub fn sh_quote(s: &str) -> String {
    format!("'{}'", s.replace('\'', r"'\''"))
}

///
pub fn login_shell() -> String {
    std::env::var("SHELL").unwrap_or_else(|_| "/bin/zsh".into())
}

///
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "liveness", rename_all = "snake_case")]
pub enum Liveness {
    Hosted {
        socket: PathBuf,
        pid: u32,
        #[serde(default,skip_serializing_if="Option::is_none")]
        admission: Option<String>,
    },
    External { handle: String },
    Restorable,
}

///
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum SessionState {
    #[default]
    Idle,
    Busy {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        what: Option<String>,
    },
    Waiting {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        why: Option<String>,
    },
    ///
    Scheduled {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        next_at_ms: Option<u64>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        interval_seconds: Option<u64>,
    },
    Exited { code: i32 },
}

pub const REVIEW_PENDING_REASON: &str = "查看结果";
pub const STOPPED_REASON: &str = "已停止";

///
pub const BACKGROUND_WORK: &str = "后台";

///
pub const ONGOING_SUSPENDED: &str = "持续任务已暂停";

impl SessionState {
    pub fn wants_attention(&self) -> bool {
        matches!(self, Self::Waiting { .. }) || matches!(self, Self::Exited { code } if *code != 0)
    }

    pub fn acknowledge_on_open(&mut self) {
        if matches!(self, Self::Waiting { why: Some(why) } if why == REVIEW_PENDING_REASON || why == STOPPED_REASON) {
            *self = Self::Idle;
        }
    }
}

/// A user clear applies only to the same journal generation and earlier events.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileChangeCursor {
    pub generation: String,
    pub sequence: u64,
}

/// A shell's original input, before alias expansion. History is bounded per tab.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShellCommand {
    pub command: String,
    pub cwd: PathBuf,
    /// Unix seconds, captured when execution begins (not when the broker reconnects).
    pub started_at: u64,
}

impl ShellCommand {
    pub fn valid(&self) -> bool {
        !self.command.trim().is_empty() && self.command.len() <= 8192
            && !self.command.chars().any(|c| c.is_control() && c != '\n' && c != '\t')
            && self.valid_cwd()
    }

    pub fn valid_cwd(&self) -> bool {
        self.cwd.is_absolute() && self.cwd.as_os_str().len() <= 4096
            && !self.cwd.to_string_lossy().chars().any(char::is_control)
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Session {
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub program_records: Vec<crate::program_status::ProgramRecord>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub shell_commands: Vec<ShellCommand>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub creation: Option<crate::creation::Intent>,
    pub id: SessionId,
    #[serde(flatten)]
    pub kind: SessionKind,
    ///
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub archived: bool,
    pub title: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub renamed: bool,
    ///
    ///
    #[serde(
        default,
        alias = "terminal_title",
        skip_serializing_if = "Option::is_none"
    )]
    pub content_title: Option<String>,
    ///
    ///
    ///
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub task: Option<String>,
    ///
    ///
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub foreground: Option<String>,
    #[serde(flatten)]
    pub state: SessionState,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub terminal_reports: bool,
    #[serde(flatten)]
    pub liveness: Liveness,
    pub created_at: u64,
    ///
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub snapshot: Option<Vec<u8>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent: Option<SessionId>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent: Option<AgentSession>,
    ///
    ///
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub host_build: Option<String>,
    ///
    ///
    ///
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub touched: Vec<String>,
    /// Thread whose explicit callbacks or own journal initialized the native Codex list.
    /// Legacy filesystem observations have no reliable session ownership.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub touched_thread: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub touched_after: Option<FileChangeCursor>,
    ///
    ///
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handoff: Option<String>,
    ///
    ///
    #[serde(default, skip_serializing_if = "Option::is_none", deserialize_with = "lenient_progress")]
    pub progress: Option<TerminalProgress>,
}

///
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TerminalProgress {
    pub state: ProgressState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub percent: Option<u8>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ProgressState {
    Normal,
    Error,
    Indeterminate,
    Paused,
}

fn lenient_progress<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<TerminalProgress>, D::Error> {
    let value = serde_json::Value::deserialize(d)?;
    Ok(serde_json::from_value(value).ok())
}

///
pub const MAX_TOUCHED: usize = 200;

pub const MAX_HANDOFF_LINES: usize = 3;
pub const MAX_HANDOFF_LINE: usize = 200;

pub fn sanitize_handoff(raw: &str) -> String {
    raw.lines()
        .map(|line| {
            line.chars()
                .filter(|c| !c.is_control())
                .take(MAX_HANDOFF_LINE)
                .collect::<String>()
                .trim()
                .to_string()
        })
        .filter(|line| !line.is_empty())
        .take(MAX_HANDOFF_LINES)
        .collect::<Vec<_>>()
        .join("\n")
}

impl Session {
    pub fn is_shell_session(&self) -> bool {
        let SessionKind::Terminal { command, .. } = &self.kind else { return false; };
        command.is_empty() || (command.first().is_some_and(|s| {
            matches!(std::path::Path::new(s).file_name().and_then(|s| s.to_str()),
                Some("zsh" | "bash" | "sh" | "fish" | "dash" | "ksh"))
        }) && command.iter().skip(1).all(|s| matches!(s.as_str(), "-l" | "-i" | "-il" | "-li" | "--login")))
    }

    pub fn shell_input_ready(&self) -> bool {
        self.is_shell_session() && !self.archived && matches!(self.liveness, Liveness::Hosted { .. })
            && matches!(self.state, SessionState::Idle)
            && self.foreground.as_deref().is_some_and(|p| matches!(p, "zsh" | "bash" | "sh" | "fish" | "dash" | "ksh"))
    }

    /// A hidden helper terminal that only shows another session's official TUI.
    pub fn is_tui_view(&self) -> bool {
        matches!(&self.kind, SessionKind::Terminal { command, env, .. }
            if crate::agent_session::is_tui_view(command, env))
    }

    /// Known launchers can exec a differently named runtime (bun, node, a versioned binary).
    pub fn terminal_agent_brand(&self) -> Option<&str> {
        let SessionKind::Terminal { command, .. } = &self.kind else { return None };
        let brand = |name: &str| match name {
            "claude" => Some("claude"), "codex" => Some("codex"), "opencode" => Some("opencode"),
            "agy" | "antigravity" => Some("antigravity"), "texo-agent" => Some("texo-agent"),
            "mcode" | "minimax" => Some("minimax"), "kimi" => Some("kimi"), "grok" => Some("grok"),
            "dsh-tui" | "deepseek-tui" | "deepseek" => Some("deepseek"),
            "pi" => Some("pi"), "crush" => Some("crush"), _ => None,
        };
        if let Some(current) = self.foreground.as_deref().and_then(brand) { return Some(current); }
        let name = std::path::Path::new(command.first()?).file_name()?.to_str()?;
        if name == "texo" {
            return match command.get(1)?.as_str() {
                "minimax-tui" => Some("minimax"), "grok-tui" => Some("grok"), "kimi-tui" => Some("kimi"), "deepseek-tui" => Some("deepseek"), _ => None
            };
        }
        brand(name)
    }

    pub fn is_native_codex(&self) -> bool {
        matches!(self.kind, SessionKind::AgentStream { .. })
            && self.agent.as_ref().is_some_and(|agent| agent.tool == AgentTool::Codex)
    }

    ///
    ///
    ///
    pub fn display_name(&self) -> &str {
        if self.renamed {
            return &self.title;
        }
        self.task
            .as_deref()
            .or(self.content_title.as_deref())
            .or(self.foreground.as_deref())
            .unwrap_or(&self.title)
    }
}

pub const MAX_TITLE: usize = 200;

///
///
pub fn sanitize_title(raw: &str) -> String {
    raw.chars()
        .filter(|c| !c.is_control())
        .take(MAX_TITLE)
        .collect::<String>()
        .trim()
        .to_string()
}

pub const BLANK_PAGE: &str = "about:blank";

///
///
///
///
///
///
///
///
pub fn normalize_url(raw: &str) -> String {
    strip_userinfo(&complete_scheme(raw))
}

fn complete_scheme(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return BLANK_PAGE.to_string();
    }
    if trimmed.contains("://") || trimmed.starts_with("about:") || trimmed.starts_with("data:") {
        return trimmed.to_string();
    }
    if let Some(path) = local_path(trimmed) {
        return format!("file://{}", escape_path(&path));
    }
    let authority = trimmed.split(['/', '?', '#']).next().unwrap_or(trimmed);
    let host_part = authority.rsplit('@').next().unwrap_or(authority);
    let host = host_part.split(':').next().unwrap_or(host_part);
    let local = host == "localhost"
        || host.ends_with(".localhost")
        || host == "127.0.0.1"
        || host == "0.0.0.0";
    format!("{}{trimmed}", if local { "http://" } else { "https://" })
}

///
///
///
fn local_path(trimmed: &str) -> Option<String> {
    if trimmed.starts_with("//") {
        return None;
    }
    if trimmed.starts_with('/') {
        return Some(trimmed.to_string());
    }
    let home = std::env::var("HOME").ok().filter(|h| !h.is_empty())?;
    if trimmed == "~" {
        return Some(home);
    }
    trimmed
        .strip_prefix("~/")
        .map(|rest| format!("{home}/{rest}"))
}

///
///
///
/// ```text
/// ```
///
///
///
fn escape_path(path: &str) -> String {
    const SAFE: &[u8] = b"!$&'()*+,-./:;=@_~";
    let bytes = path.as_bytes();
    let mut out = String::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'%'
            && i + 2 < bytes.len()
            && bytes[i + 1].is_ascii_hexdigit()
            && bytes[i + 2].is_ascii_hexdigit()
        {
            out.push_str(&path[i..i + 3]);
            i += 3;
            continue;
        }
        if b.is_ascii_alphanumeric() || SAFE.contains(&b) {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
        i += 1;
    }
    out
}

///
///
fn strip_userinfo(url: &str) -> String {
    let Some(scheme_end) = url.find("://") else {
        return url.to_string();
    };
    let after = scheme_end + 3;
    let authority_end = url[after..]
        .find(['/', '?', '#'])
        .map_or(url.len(), |i| after + i);
    let Some(at) = url[after..authority_end].rfind('@') else {
        return url.to_string();
    };
    format!("{}{}", &url[..after], &url[after + at + 1..])
}


#[cfg(test)]
mod tests {
    use super::*;

    fn sample() -> Session {
        Session {
            creation: None,
            id: SessionId::from_raw("a3f9k2"),
            kind: SessionKind::Terminal {
                command: vec!["claude".into()],
                cwd: PathBuf::from("/tmp"),
                env: vec![],
                login: false,
                tmux: false,
            },
            title: "claude".into(),
            archived: false,
            foreground: None,
            shell_commands: Vec::new(),
            program_records: vec![],
            terminal_reports: false,
            renamed: false,
            content_title: None,
            task: None,
            state: SessionState::Waiting {
                why: Some("批权限".into()),
            },
            liveness: Liveness::Hosted {
                socket: PathBuf::from("/tmp/s-a3f9k2.sock"),
                pid: 4242,
                admission:None,
            },
            created_at: 1_754_400_000_000,
            snapshot: None,
            parent: None,
            agent: None,
            host_build: None,
            touched: Vec::new(),
            touched_thread: None,
            touched_after: None,
            handoff: None,
            progress: None,
        }
    }

    #[test]
    fn a_hand_picked_name_is_never_overwritten_by_an_automatic_one() {
        let mut s = sample();
        s.title = "我的会话".into();
        s.renamed = true;
        s.content_title = Some("npm run dev".into());
        s.foreground = Some("node".into());
        assert_eq!(s.display_name(), "我的会话");
    }

    #[test]
    fn without_a_hand_picked_name_the_most_informative_one_wins() {
        let mut s = sample();
        s.title = "zsh".into();
        assert_eq!(s.display_name(), "zsh", "什么都没有就退回命令");

        s.foreground = Some("claude".into());
        assert_eq!(s.display_name(), "claude", "此刻在跑什么比起进程时的命令准");

        s.content_title = Some("Claude Code".into());
        assert_eq!(s.display_name(), "Claude Code", "程序自己写的标题比进程名具体");

        s.task = Some("整理今日的热门新闻".into());
        assert_eq!(s.display_name(), "整理今日的热门新闻");
    }

    #[test]
    fn a_hand_picked_name_beats_even_the_reported_task() {
        let mut s = sample();
        s.title = "我的会话".into();
        s.renamed = true;
        s.task = Some("整理今日的热门新闻".into());
        assert_eq!(s.display_name(), "我的会话");
    }

    #[test]
    fn names_from_untrusted_sources_are_stripped_and_capped() {
        assert_eq!(sanitize_title("  a\x1b[31mb\nc  "), "a[31mbc");
        assert_eq!(sanitize_title(&"x".repeat(1000)).chars().count(), MAX_TITLE);
        assert_eq!(sanitize_title("   "), "");
    }

    #[test]
    fn a_web_session_shows_the_page_title_not_the_address() {
        let mut s = sample();
        s.kind = SessionKind::Web {
            url: "http://localhost:3000/settings".into(),
            profile: None,
            on_host: false,
            binding_generation: 0, metadata_revision:0,
        };
        s.title = "http://localhost:3000/settings".into();
        assert_eq!(s.display_name(), "http://localhost:3000/settings");

        s.content_title = Some("设置 · 我的应用".into());
        assert_eq!(s.display_name(), "设置 · 我的应用");
    }

    #[test]
    fn a_bare_host_gets_a_scheme_and_localhost_gets_the_plain_one() {
        assert_eq!(normalize_url("ghostty.org"), "https://ghostty.org");
        assert_eq!(
            normalize_url("  ghostty.org/docs  "),
            "https://ghostty.org/docs",
            "两头的空白是手抖或者复制粘贴带来的，不该进地址"
        );
        assert_eq!(
            normalize_url("https://ghostty.org"),
            "https://ghostty.org",
            "已经有 scheme 的原样放行"
        );

        assert_eq!(normalize_url("localhost:3000"), "http://localhost:3000");
        assert_eq!(normalize_url("127.0.0.1:8080/x"), "http://127.0.0.1:8080/x");

        assert_eq!(normalize_url("   "), BLANK_PAGE);
        assert_eq!(normalize_url(BLANK_PAGE), BLANK_PAGE);
    }

    #[test]
    fn a_local_path_becomes_a_file_url() {
        assert_eq!(normalize_url("/Users/a/b.jpg"), "file:///Users/a/b.jpg");
        assert_eq!(
            normalize_url("  /tmp/screenshot-461.001s.jpg  "),
            "file:///tmp/screenshot-461.001s.jpg"
        );

        assert_eq!(normalize_url("/tmp/a#1.jpg"), "file:///tmp/a%231.jpg");
        assert_eq!(normalize_url("/tmp/q?x.jpg"), "file:///tmp/q%3Fx.jpg");

        assert_eq!(
            normalize_url("/tmp/我 的.jpg"),
            "file:///tmp/%E6%88%91%20%E7%9A%84.jpg"
        );
        assert_eq!(
            normalize_url("/tmp/my%20file.jpg"),
            "file:///tmp/my%20file.jpg"
        );
        assert_eq!(normalize_url("/tmp/100%.jpg"), "file:///tmp/100%25.jpg");

        assert_eq!(normalize_url("/tmp/a@b.txt"), "file:///tmp/a@b.txt");

        let home = std::env::var("HOME").expect("测试环境总有 HOME");
        assert_eq!(normalize_url("~/a.png"), format!("file://{home}/a.png"));
        assert_eq!(normalize_url("~"), format!("file://{home}"));
        assert_eq!(normalize_url("example.com/~a"), "https://example.com/~a");

        assert_eq!(normalize_url("//example.com/x"), "https:////example.com/x");
    }

    #[test]
    fn embedded_credentials_never_survive_into_the_stored_url() {
        assert_eq!(
            normalize_url("https://admin:s3cret@example.com/panel"),
            "https://example.com/panel"
        );
        assert_eq!(
            normalize_url("https://admin@example.com"),
            "https://example.com",
            "只有用户名也一样要摘"
        );

        assert_eq!(
            normalize_url("https://user:a@b.com@example.com/x"),
            "https://example.com/x"
        );

        assert_eq!(
            normalize_url("https://example.com/files/a@b.txt"),
            "https://example.com/files/a@b.txt"
        );
        assert_eq!(
            normalize_url("https://example.com/?to=a@b.com"),
            "https://example.com/?to=a@b.com"
        );

        assert_eq!(
            normalize_url("admin:pw@localhost:3000/x"),
            "http://localhost:3000/x"
        );
    }

    #[test]
    fn session_survives_a_json_round_trip() {
        let before = sample();
        let json = serde_json::to_string(&before).unwrap();
        let after: Session = serde_json::from_str(&json).unwrap();

        assert_eq!(after.id, before.id);
        assert_eq!(after.kind, before.kind);
        assert_eq!(after.state, before.state);
        assert_eq!(after.liveness, before.liveness);
    }

    #[test]
    fn flattened_enums_stay_distinguishable_on_the_wire() {
        let json = serde_json::to_value(sample()).unwrap();
        assert_eq!(json["kind"], "terminal");
        assert_eq!(json["state"], "waiting");
        assert_eq!(json["liveness"], "hosted");
    }

    fn handle(tool: AgentTool) -> AgentSession {
        AgentSession {
            tool,
            id: "df9915da-cfaa-4f7b-9507-b249e16c600c".into(),
            cwd: PathBuf::from("/Users/me/proj"),
        }
    }

    #[test]
    fn restoring_a_claude_session_resumes_that_exact_conversation() {
        let argv = handle(AgentTool::Claude).restore_argv("/bin/zsh").unwrap();
        assert_eq!(&argv[..4], &["/bin/zsh", "-l", "-i", "-c"]);
        assert!(
            argv[4].contains("claude' '--resume' 'df9915da-cfaa-4f7b-9507-b249e16c600c'"),
            "要带上 id，不然就退化成「按 cwd 挑最近那段」：{}",
            argv[4]
        );
    }

    #[test]
    fn restoring_antigravity_uses_exact_conversation_id() {
        let argv = handle(AgentTool::Antigravity).restore_argv("/bin/zsh").unwrap();
        assert!(argv[4].contains("agy' '--conversation' 'df9915da-cfaa-4f7b-9507-b249e16c600c'"));
        assert!(!argv[4].contains("--continue"));
        assert_eq!(serde_json::to_string(&AgentTool::Antigravity).unwrap(), "\"antigravity\"");
    }

    #[test]
    fn restoring_opencode_uses_exact_session_id() {
        let argv = handle(AgentTool::OpenCode).restore_argv("/bin/zsh").unwrap();
        assert!(argv[4].contains("opencode' '--session' 'df"));
        assert_eq!(serde_json::to_string(&AgentTool::OpenCode).unwrap(), "\"opencode\"");
    }

    #[test]
    fn restoring_a_codex_session_uses_its_own_spelling() {
        let argv = handle(AgentTool::Codex).restore_argv("/bin/zsh").unwrap();
        assert!(argv[4].contains("codex' 'resume' 'df"), "{}", argv[4]);
    }

    #[test]
    fn a_restored_session_falls_back_to_a_shell_instead_of_dying() {
        let argv = handle(AgentTool::Claude).restore_argv("/bin/zsh").unwrap();
        assert!(argv[4].contains("; exec '/bin/zsh' -l"), "{}", argv[4]);
    }

    #[test]
    fn a_failed_resume_leaves_a_line_saying_so() {
        let argv = handle(AgentTool::Claude).restore_argv("/bin/zsh").unwrap();
        let script = &argv[4];
        assert!(script.contains("[texo]"), "得留个能认出来的前缀：{script}");
        assert!(script.contains("claude exited"), "{script}");
        let note = script.find("[texo]").unwrap();
        let exec = script.find("; exec ").unwrap();
        assert!(note < exec, "这行得在落回 shell 之前打出来：{script}");
    }

    #[test]
    fn a_leftover_deepseek_handle_is_kept_but_not_resumed() {
        let handle: AgentSession = serde_json::from_value(serde_json::json!({
            "tool": "deepseek", "id": "session-df9915da", "cwd": "/Users/me/proj"
        }))
        .unwrap();
        assert_eq!(handle.tool, AgentTool::Unknown("deepseek".into()));
        assert_eq!(handle.restore_argv("/bin/zsh"), None);
        assert_eq!(serde_json::to_value(&handle).unwrap()["tool"], "deepseek");
    }

    #[test]
    fn an_unknown_tool_survives_the_ledger_instead_of_wiping_it() {
        let json = r#"{"tool":"qwen-coder","id":"abc-123","cwd":"/Users/me/proj"}"#;
        let agent: AgentSession = serde_json::from_str(json).unwrap();
        assert_eq!(agent.tool, AgentTool::Unknown("qwen-coder".into()));
        assert_eq!(agent.tool.as_str(), "qwen-coder");

        let back = serde_json::to_value(&agent).unwrap();
        assert_eq!(back["tool"], "qwen-coder", "写回不能洗掉原名：{back}");
    }

    #[test]
    fn an_unknown_tool_is_never_resumed_by_guesswork() {
        let agent = AgentSession {
            tool: AgentTool::Unknown("qwen-coder".into()),
            id: "abc-123".into(),
            cwd: PathBuf::from("/tmp"),
        };
        assert_eq!(agent.restore_argv("/bin/zsh"), None);
    }

    #[test]
    fn known_tools_never_decode_into_the_unknown_bucket() {
        let a: AgentTool = serde_json::from_str(r#""claude""#).unwrap();
        assert_eq!(a, AgentTool::Claude);
        let b: AgentTool = serde_json::from_str(r#""codex""#).unwrap();
        assert_eq!(b, AgentTool::Codex);
    }

    #[test]
    fn an_agent_id_that_could_break_out_of_the_command_is_refused() {
        assert!(valid_agent_id("df9915da-cfaa-4f7b-9507-b249e16c600c"));
        assert!(valid_agent_id("019f_2a.b-1"));
        assert!(!valid_agent_id(""));
        assert!(!valid_agent_id("a'; rm -rf ~; echo '"));
        assert!(!valid_agent_id("a b"));
        assert!(!valid_agent_id("$(whoami)"));
        assert!(!valid_agent_id(&"a".repeat(MAX_AGENT_ID + 1)));
    }

    #[test]
    fn a_session_without_an_agent_handle_does_not_grow_the_state_file() {
        let json = serde_json::to_value(sample()).unwrap();
        assert!(json.get("agent").is_none(), "{json}");
    }

    #[test]
    fn only_waiting_and_failure_ask_for_attention() {
        assert!(SessionState::Waiting { why: None }.wants_attention());
        assert!(SessionState::Exited { code: 1 }.wants_attention());
        assert!(!SessionState::Exited { code: 0 }.wants_attention());
        assert!(!SessionState::Idle.wants_attention());
        assert!(!SessionState::Busy { what: None }.wants_attention());
    }

    #[test]
    fn restoring_kimi_grok_minimax_and_deepseek_tui_use_exact_session_ids() {
        for (tool, expected_bin, expected_flag, expected_wire) in [
            (AgentTool::Kimi, "kimi", "--session", "kimi"),
            (AgentTool::Grok, "grok", "--resume", "grok"),
            (AgentTool::MiniMax, "mcode", "--resume", "minimax"),
            (AgentTool::DeepSeekTui, "dsh-tui", "--resume", "deepseek-tui"),
        ] {
            assert_eq!(tool.as_str(), expected_wire);
            assert_eq!(AgentTool::parse(expected_wire), Some(tool.clone()));
            let argv = handle(tool).restore_argv("/bin/zsh").unwrap();
            assert!(
                argv[4].contains(&format!("{expected_bin}' '{expected_flag}' 'df9915da")),
                "unexpected restore argv for {expected_wire}: {}",
                argv[4]
            );
        }
    }

    #[test]
    fn terminal_agent_brand_falls_back_from_runtime_foreground_and_recognizes_shell_agents() {
        let mut claude = sample();
        claude.kind = SessionKind::Terminal {
            command: vec!["claude".into(), "--dangerously-skip-permissions".into()],
            cwd: PathBuf::from("/tmp"),
            env: vec![],
            login: true,
            tmux: false,
        };
        claude.foreground = Some("2.1.339".into());
        assert_eq!(claude.terminal_agent_brand(), Some("claude"));

        claude.foreground = Some("zsh".into());
        assert_eq!(claude.terminal_agent_brand(), Some("claude"));

        for (command, foreground, expected) in [
            (vec!["codex"], Some("node"), Some("codex")),
            (vec!["kimi"], Some("Python"), Some("kimi")),
            (vec!["mcode"], Some("node"), Some("minimax")),
            (vec!["dsh-tui"], Some("node"), Some("deepseek")),
            (vec!["texo", "deepseek-tui"], Some("node"), Some("deepseek")),
            (vec![], Some("claude"), Some("claude")),
            (vec!["/bin/zsh", "-l"], Some("mcode"), Some("minimax")),
            (vec!["/bin/zsh", "-l"], Some("dsh-tui"), Some("deepseek")),
            (vec!["/bin/zsh", "-l"], Some("agy"), Some("antigravity")),
            (vec!["/bin/zsh", "-l"], Some("zsh"), None),
            (vec!["/bin/zsh", "-l"], Some("Python"), None),
        ] {
            let mut s = sample();
            s.kind = SessionKind::Terminal {
                command: command.into_iter().map(str::to_owned).collect(),
                cwd: PathBuf::from("/tmp"),
                env: vec![],
                login: false,
                tmux: false,
            };
            s.foreground = foreground.map(str::to_owned);
            assert_eq!(s.terminal_agent_brand(), expected);
        }
    }
}
