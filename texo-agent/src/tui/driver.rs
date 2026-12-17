use super::{
    Action, Panel,
    composer::{Composer, Editor},
    history::History,
    input::{self, Key, Terminal},
};
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{
    io::{self, Write},
    path::{Path, PathBuf},
    process::Stdio,
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    process::{ChildStdin, Command},
    signal::unix::{SignalKind, signal},
    sync::mpsc,
};

#[derive(Clone, Copy, PartialEq)]
enum Page {
    Tasks,
    Diff,
    Usage,
    Host,
    Help,
    Settings,
    Review,
    Pool,
}

struct Driver {
    composer: Composer,
    settings: super::settings::Settings,
    pool: super::pool::Pool,
    credential: Option<(Value, String)>,
    history: History,
    panels: Vec<Box<dyn Panel>>,
    field: Editor,
    palette: bool,
    cwd: PathBuf,
    ready: bool,
    view: super::viewport::Viewport,
    overlay: super::viewport::Viewport,
    page: Option<Page>,
    body_focus: bool,
    question_hidden: bool,
    palette_field: Editor,
    session: String,
    transcript: super::transcript::Transcript,
    tools: super::tools::Tools,
    tasks: super::tasks::Tasks,
    usage: super::usage::Usage,
    activity: super::diagnostics::Activity,
    host: super::host::Host,
    dimensions: (usize, usize),
    notice: String,
    last_prompt: Option<String>,
    resend_attachments: Vec<crate::protocol::Attachment>,
    resend_requires_files: bool,
    painted: Vec<String>,
    size: (usize, usize),
}

async fn send(tx: &mut ChildStdin, cmd: Value) -> Result<()> {
    let mut line = serde_json::to_vec(&cmd)?;
    line.push(b'\n');
    tx.write_all(&line).await?;
    Ok(())
}

impl Driver {
    fn new(cwd: PathBuf) -> Self {
        Self {
            composer: Default::default(),
            settings: Default::default(),
            pool: Default::default(),
            credential: None,
            field: Default::default(),
            palette: false,
            cwd,
            panels: super::panels(),
            history: Default::default(),
            ready: false,
            view: Default::default(),
            overlay: Default::default(),
            page: None,
            body_focus: false,
            palette_field: Default::default(),
            question_hidden: false,
            session: String::new(),
            transcript: Default::default(),
            tasks: Default::default(),
            tools: Default::default(),
            usage: Default::default(),
            host: Default::default(),
            activity: Default::default(),
            dimensions: (80, 20),
            notice: String::new(),
            last_prompt: None,
            resend_attachments: vec![],
            resend_requires_files: false,
            painted: vec![],
            size: (0, 0),
        }
    }
    fn focus(&self) -> Option<&str> {
        self.panels.iter().find_map(|p| p.focus())
    }
    fn modal(&self) -> bool {
        self.palette || (self.page.is_none() && !self.question_hidden && self.focus().is_some())
    }
    fn active_view(&mut self) -> &mut super::viewport::Viewport {
        if self.page.is_some() {
            &mut self.overlay
        } else {
            &mut self.view
        }
    }
    fn overlay_text(&mut self, text: &str, reset: bool) {
        if reset {
            self.overlay = Default::default();
            self.overlay.push(text);
            self.overlay.top();
        } else {
            self.overlay.replace(0, text);
        }
    }
    fn open(&mut self, page: Page) -> Result<Option<Action>> {
        let text = match page {
            Page::Tasks => self.tasks.render(),
            Page::Diff => {
                super::tools::diff(&self.cwd).unwrap_or_else(|e| format!("Repository Diff · {e:#}"))
            }
            Page::Usage => self.usage.render(),
            Page::Host => self.host.render(),
            Page::Help => if crate::edition::diagnostics_enabled() { HELP.into() } else { HELP.replace("/logs export DIR · ", "") },
            Page::Settings => self.settings.render(),
            Page::Review => self.settings.review(),
            Page::Pool if !self.settings.pool_enabled => "当前 runtime 未声明号池能力".into(),
            Page::Pool => self.pool.render(),
        };
        self.overlay_text(&text, true);
        self.page = Some(page);
        Ok(match page {
            Page::Pool if self.settings.pool_enabled => Some(Action::Send(
                json!({"type":"go_pool_query","request_id":crate::protocol::id("pool")}),
            )),
            Page::Tasks => Some(Action::Send(self.tasks.command("/tasks")?)),
            Page::Host => Some(Action::Send(
                json!({"type":"runtime_status","request_id":crate::protocol::id("host")}),
            )),
            Page::Usage => Some(Action::Send(json!({"type":"refresh_usage"}))),
            _ => Some(Action::Show(String::new())),
        })
    }
    fn frame(&mut self, cols: usize, rows: usize) -> String {
        use super::viewport::clean;
        let mode = if self.credential.is_some() {
            "API key hidden · Enter confirm · Esc cancel"
        } else if self.palette {
            "command"
        } else if self.modal() {
            "answer"
        } else if self.page.is_some() {
            "panel"
        } else if self.body_focus {
            "history"
        } else if self.composer.queued {
            "queued"
        } else if self.composer.locked() {
            "sending"
        } else if self.history.turn.is_some() {
            "steer"
        } else {
            "draft"
        };
        let edit = if self.palette {
            &self.palette_field
        } else if self.modal() {
            &self.field
        } else {
            &self.composer.editor
        };
        let label = if cols < 12 {
            "> ".to_string()
        } else {
            format!("[{mode} · {}] ", self.composer.attachments.len())
        };
        let editor = if self.credential.is_some() {
            "▏".into()
        } else {
            clean(&edit.view(
                cols.saturating_sub(label.chars().count()),
                (rows / 3).clamp(1, 4),
            ))
        };
        if rows < 4 {
            return if rows == 1 {
                format!("{label}{editor}")
            } else {
                format!("Enter✓ Esc×\n{label}{editor}")
            };
        }
        let height = rows.saturating_sub(2 + editor.split('\n').count()).max(1);
        self.dimensions = (cols, height);
        let mut body = self.active_view().screen(cols, height);
        body.resize(height, String::new());
        let status = if !self.notice.is_empty() {
            self.notice.clone()
        } else if let Some(retry) = self.activity.countdown(std::time::Instant::now()) {
            retry
        } else if self.view.browsing() {
            format!("History · {} unread · Ctrl-B bottom", self.view.unread())
        } else {
            "Following · PgUp history · Ctrl-P command · /help".into()
        };
        let hint = if cols < 26 && self.modal() {
            "Enter✓ Esc×"
        } else if self.modal() {
            "Enter confirm · Esc close"
        } else {
            "Tab focus · Esc back · Ctrl-T thinking"
        };
        format!(
            "{}\n{}\n{}\n{label}{editor}",
            body.join("\n"),
            super::viewport::wrap(hint, cols)[0].1,
            super::viewport::wrap(&clean(&status).replace('\n', " "), cols)[0].1
        )
    }
    fn draw(&mut self) -> Result<()> {
        let mut size: libc::winsize = unsafe { std::mem::zeroed() };
        unsafe {
            libc::ioctl(1, libc::TIOCGWINSZ, &mut size);
        }
        let cols = if size.ws_col == 0 {
            80
        } else {
            size.ws_col.into()
        };
        let rows = if size.ws_row == 0 {
            24
        } else {
            size.ws_row.into()
        };
        let frame = self.frame(cols, rows);
        let lines: Vec<_> = frame.split('\n').map(str::to_owned).collect();
        let mut first = 0;
        let mut scroll = 0;
        if self.size == (cols, rows) {
            let prefix = |offset: usize| {
                lines
                    .iter()
                    .zip(self.painted.iter().skip(offset))
                    .take_while(|(a, b)| a == b)
                    .count()
            };
            first = prefix(0);
            if first == lines.len() && first == self.painted.len() {
                return Ok(());
            }
            // A following viewport usually advances by just one line. Shift
            // the old cells before painting the new tail to avoid flooding a PTY.
            if first == 0 && !lines[0].is_empty() {
                for (offset, row) in self.painted.iter().enumerate().skip(1) {
                    if row == &lines[0] {
                        let count = prefix(offset);
                        if count > first && count >= 2 {
                            first = count;
                            scroll = offset;
                        }
                    }
                }
            }
        }
        self.size = (cols, rows);
        let mut out = io::stdout().lock();
        if scroll > 0 {
            write!(out, "\x1b[{scroll}S")?;
        }
        write!(
            out,
            "\x1b[?7l\x1b[{};1H\x1b[J{}",
            first + 1,
            lines[first..].join("\r\n")
        )?;
        self.painted = lines;
        out.flush()?;
        Ok(())
    }
    async fn event(&mut self, e: Value, tx: &mut ChildStdin) -> Result<()> {
        if !self.history.accept(&e) {
            return Ok(());
        }
        let kind = e["type"].as_str().unwrap_or("");
        let live = !self.history.replaying;
        if kind == "user_message" {
            self.last_prompt = e["text"].as_str().map(str::to_owned);
            self.resend_requires_files = ["files", "images"]
                .iter()
                .any(|k| e[k].as_array().is_some_and(|a| !a.is_empty()));
            self.resend_attachments = if live && self.composer.accepted(&e) {
                std::mem::take(&mut self.composer.attachments)
            } else {
                vec![]
            };
        }
        if live {
            self.composer.receipt(&e);
            if kind == "session_started" {
                self.ready = true;
            }
        }
        let old = self.focus().map(String::from);
        let transcript_event = self.transcript.event(&e, &mut self.view);
        let mut dirty = transcript_event || self.tools.event(&e, &mut self.view);
        if kind == "session_started" && live {
            self.session = e["session_id"].as_str().unwrap_or("").into();
            self.host = Default::default();
        }
        if self.settings.observe(&e) {
            let text = match self.page {
                Some(Page::Settings) => Some(self.settings.render()),
                Some(Page::Review) => Some(self.settings.review()),
                _ => None,
            };
            if let Some(text) = text {
                self.overlay_text(&text, false);
                dirty = true;
            }
            if matches!(kind, "configuration_error" | "model_selection_error") {
                self.notice = e["message"].as_str().unwrap_or("选择失败").into();
                dirty = true;
            }
        }
        if kind == "go_pool_snapshot" {
            self.pool.update(e.clone());
            if self.page == Some(Page::Pool) {
                self.overlay_text(&self.pool.render(), false);
                dirty = true;
            }
        }
        if self.tasks.event(&e) {
            if self.page == Some(Page::Tasks) {
                self.overlay_text(&self.tasks.render(), false);
                dirty = true;
            }
            if kind.starts_with("subagent_") || kind == "task_control_receipt" {
                self.view.push(&format!(
                    "{kind} · {} {}",
                    e["agent_id"]
                        .as_str()
                        .or(e["request"]["task_id"].as_str())
                        .unwrap_or(""),
                    e["phase"].as_str().unwrap_or("")
                ));
                dirty = true;
            }
        }
        if self.usage.event(&e) && self.page == Some(Page::Usage) {
            self.overlay_text(&self.usage.render(), false);
            dirty = true;
        }
        if kind == "runtime_status" && live {
            self.host.update(&e);
            if self.page == Some(Page::Host) {
                self.overlay_text(&self.host.render(), false);
                dirty = true;
            }
        }
        if matches!(kind, "protocol_error" | "task_control_error") && self.page.is_some() {
            self.notice = e["message"].as_str().unwrap_or("Request failed").into();
            dirty = true;
        }
        dirty |= kind == "model_activity";
        let activity = self.activity.event(&e, std::time::Instant::now(), live);
        let row = self.history.project(&e);
        if let Some(row) = activity.or(row)
            && !transcript_event
            && e["tasks"].is_null()
        {
            self.view.push(&row);
            dirty = true;
        }
        for p in &mut self.panels {
            if let Some(row) = p.event(&e) {
                self.view.push(&row);
                dirty = true;
            }
        }
        if old.as_deref() != self.focus() {
            self.field = Editor::default();
            self.palette = false;
            self.page = None;
            self.question_hidden = false;
            dirty = true
        }
        if live
            && matches!(kind, "turn_completed" | "turn_failed" | "turn_cancelled")
            && self.composer.queued
        {
            self.composer.queued = false;
            if let Some(cmd) = self.composer.submit(None, true)? {
                send(tx, cmd).await?
            }
        }
        if live {
            let status = match kind {
                "session_started" | "turn_cancelled" => Some("idle"),
                "turn_started" => Some("working"),
                "user_input_resolved" | "approval_resolved" if self.focus().is_none() => {
                    Some("working")
                }
                "user_input_required" => Some("blocked:kind=question"),
                "approval_required" => Some("blocked:kind=permission"),
                "turn_completed" => Some("done"),
                "turn_failed" => Some("error"),
                _ => None,
            };
            if let Some(state) = status {
                write!(io::stdout(), "\x1b]7501;app=texo-agent:state={state}\x07")?;
                dirty = true;
            }
        }
        if dirty {
            self.draw()?
        }
        Ok(())
    }
    fn command(&mut self, line: &str) -> Result<Option<Action>> {
        let (verb, arg) = line.split_once(' ').unwrap_or((line, ""));
        ensure!(
            !self.palette || verb.starts_with('/'),
            "Commands start with /"
        );
        if verb == "/question" {
            self.question_hidden = false;
        }
        for p in &mut self.panels {
            if let Some(action) = p.action(line)? {
                return Ok(Some(action));
            }
        }
        let action = match verb {
            "/attach" => {
                ensure!(!self.composer.locked(), "Draft awaiting delivery");
                let path = self.cwd.join(Path::new(arg));
                let was_empty = self.composer.empty();
                let notice = self.composer.attach(&path)?;
                if was_empty {
                    self.composer.target = self.history.turn.clone();
                }
                Action::Show(notice)
            }
            "/files" => Action::Show(
                self.composer
                    .attachments
                    .iter()
                    .enumerate()
                    .map(|(i, a)| format!("{} · {} ({})", i + 1, a.name, a.mime))
                    .collect::<Vec<_>>()
                    .join("\n"),
            ),
            "/remove" => {
                ensure!(!self.composer.locked(), "Draft awaiting delivery");
                let i: usize = arg.parse()?;
                ensure!(
                    i > 0 && i <= self.composer.attachments.len(),
                    "Invalid attachment number"
                );
                let a = self.composer.attachments.remove(i - 1);
                Action::Show(format!("Removed {}", a.name))
            }
            "/unqueue" => {
                ensure!(self.composer.queued, "No queued draft");
                self.composer.queued = false;
                Action::Show("Queue cancelled; draft retained".into())
            }
            "/settings" => return self.open(Page::Settings),
            "/models" => {
                self.settings.filter = if arg == "refresh" {
                    String::new()
                } else {
                    arg.into()
                };
                let opened = self.open(Page::Settings)?;
                if arg == "refresh" {
                    Action::Send(json!({"type":"refresh_models"}))
                } else {
                    return Ok(opened);
                }
            }
            "/model" | "/effort" | "/mode" | "/config" if arg.is_empty() => {
                return self.open(Page::Settings);
            }
            "/review" if arg.is_empty() => return self.open(Page::Review),
            "/model" | "/effort" | "/mode" | "/config" | "/review" => {
                let action = self.settings.action(verb, arg)?;
                self.open(if verb == "/review" {
                    Page::Review
                } else {
                    Page::Settings
                })?;
                action
            }
            "/pool" if arg.is_empty() => return self.open(Page::Pool),
            "/pool" => {
                let cmd = self.settings.profile(arg)?;
                self.page = Some(Page::Pool);
                self.overlay_text(&self.pool.render(), true);
                Action::Send(cmd)
            }
            "/prompts" => super::prompts::command(arg)?,

            "/compact" | "/rewind" | "/checkpoints" | "/cancel" => {
                Action::Send(json!({"type":&verb[1..]}))
            }
            "/activity" | "/memory" | "/goal" => Action::Send(json!({"type":"prompt","text":line})),
            "/tasks" => return self.open(Page::Tasks),
            "/task" => {
                let cmd = self.tasks.command(line)?;
                self.page = Some(Page::Tasks);
                self.overlay_text(&self.tasks.render(), true);
                Action::Send(cmd)
            }
            "/diff" => return self.open(Page::Diff),
            "/usage" => return self.open(Page::Usage),
            "/host" => return self.open(Page::Host),
            "/help" => return self.open(Page::Help),
            "/thinking" => {
                self.transcript.toggle(arg, &mut self.view)?;
                Action::Show(String::new())
            }
            "/logs" => {
                crate::edition::require_diagnostics()?;
                let dir = arg
                    .strip_prefix("export ")
                    .filter(|d| !d.is_empty())
                    .context("Use /logs export DIR")?;
                Action::Show(super::diagnostics::export(
                    &self.session,
                    &self.cwd.join(dir),
                )?)
            }
            _ => return Ok(None),
        };
        Ok(Some(action))
    }
    async fn key(&mut self, key: Key, tx: &mut ChildStdin) -> Result<bool> {
        self.notice.clear();
        if let Some((_, secret)) = &mut self.credential {
            match key {
                Key::Eof => return Ok(false),
                Key::Escape | Key::Interrupt => self.credential = None,
                Key::Text(s) => {
                    ensure!(
                        !s.contains(['\n', '\r']) && s.len() + secret.len() <= 65536,
                        "Invalid credential input"
                    );
                    secret.push_str(&s);
                }
                Key::Back => {
                    secret.pop();
                }
                Key::Enter => {
                    let (mut cmd, secret) = self.credential.take().unwrap();
                    cmd["api_key"] = json!(secret);
                    if cmd["type"] == "discover" {
                        let result = super::settings::discover(&cmd).await?;
                        self.overlay_text(&result, true);
                    } else {
                        send(tx, cmd).await?;
                    }
                }
                _ => {}
            }
            return Ok(true);
        }
        match key {
            Key::Eof => return Ok(false),
            Key::Interrupt => {
                if self.history.turn.is_some() {
                    send(tx, json!({"type":"cancel"})).await?
                } else {
                    return Ok(false);
                }
            }
            Key::Escape => {
                if self.palette {
                    self.palette = false;
                    self.palette_field = Default::default();
                } else if self.page == Some(Page::Tasks) && self.tasks.detail.take().is_some() {
                    self.overlay_text(&self.tasks.render(), true);
                } else if self.page.take().is_some() {
                } else if self.modal() {
                    self.question_hidden = true;
                } else {
                    self.body_focus = false;
                }
            }
            Key::Up | Key::Down
                if self.page == Some(Page::Tasks)
                    && !self.palette
                    && self.tasks.detail.is_none() =>
            {
                self.tasks.select(matches!(key, Key::Down));
                self.overlay_text(&self.tasks.render(), true);
                if let Some(id) = self.tasks.selected() {
                    self.overlay
                        .reveal(id, self.dimensions.0, self.dimensions.1);
                }
            }
            Key::Enter
                if self.page == Some(Page::Tasks)
                    && !self.palette
                    && self.tasks.detail.is_none() =>
            {
                let cmd = format!(
                    "/task status {}",
                    self.tasks
                        .selected()
                        .context("No background task selected")?
                );
                let request = self.tasks.command(&cmd)?;
                self.overlay_text(&self.tasks.render(), true);
                send(tx, request).await?;
            }
            Key::PageUp | Key::PageDown => {
                let (w, h) = self.dimensions;
                self.active_view().page(matches!(key, Key::PageUp), w, h);
            }
            Key::Bottom => self.active_view().bottom(),
            Key::Thinking => self.transcript.toggle("", &mut self.view)?,
            Key::Tab if !self.modal() => {
                let next = match self.page {
                    Some(Page::Tasks) => Some(Page::Diff),
                    Some(Page::Diff) => Some(Page::Usage),
                    Some(_) => None,
                    None if self.body_focus => Some(Page::Tasks),
                    None => {
                        self.body_focus = true;
                        return Ok(true);
                    }
                };
                if let Some(page) = next {
                    if let Some(Action::Send(cmd)) = self.open(page)? {
                        send(tx, cmd).await?
                    }
                } else {
                    self.page = None;
                    self.body_focus = false;
                }
            }
            Key::Palette => {
                self.palette = !self.palette;
                self.palette_field = Editor::default();
            }
            Key::Invalid => anyhow::bail!("Invalid or oversized input; draft retained"),
            Key::Enter | Key::Queue => {
                let modal = self.modal();
                let line = if self.palette {
                    &self.palette_field.text
                } else if modal {
                    &self.field.text
                } else {
                    &self.composer.editor.text
                }
                .clone();
                if line == "/resend" && matches!(key, Key::Enter) {
                    ensure!(
                        self.history.turn.is_none() && !self.composer.locked(),
                        "Wait for the current turn"
                    );
                    ensure!(
                        !self.palette || self.composer.empty(),
                        "Finish the current draft first"
                    );
                    ensure!(
                        self.composer.attachments.is_empty(),
                        "Finish the attachment draft first"
                    );
                    ensure!(
                        !self.resend_requires_files || !self.resend_attachments.is_empty(),
                        "Reattach the original files before resending this historical message"
                    );
                    let text = self
                        .last_prompt
                        .clone()
                        .context("No previous user message")?;
                    let mut editor = Editor::default();
                    editor.edit(Key::Text(text))?;
                    self.composer.editor = editor;
                    self.composer.attachments = self.resend_attachments.clone();
                    self.composer.target = None;
                    self.palette = false;
                    self.page = None;
                    self.body_focus = false;
                    self.notice = "用户重发 · 编辑后按 Enter 确认".into();
                    return Ok(true);
                }
                if line == "/quit" {
                    return Ok(false);
                }
                if matches!(key, Key::Enter) && (modal || line.starts_with('/')) {
                    if let Some(action) = self.command(&line)? {
                        match action {
                            Action::Show(s) => {
                                if !s.is_empty() {
                                    self.view.push(&s);
                                    self.notice = s.lines().next().unwrap_or("").into();
                                }
                            }
                            Action::Send(v) => send(tx, v).await?,
                            Action::Credential(cmd) => {
                                self.credential = Some((cmd, String::new()));
                                self.notice = "输入 API key，留空沿用已有凭据".into();
                            }
                            Action::Insert(text) => {
                                ensure!(!self.composer.locked(), "Draft awaiting delivery");
                                let mut draft = if self.palette {
                                    self.composer.editor.text.clone()
                                } else {
                                    String::new()
                                };
                                if !draft.is_empty() && !draft.ends_with("\n\n") {
                                    if !draft.ends_with('\n') {
                                        draft.push('\n');
                                    }
                                    draft.push('\n');
                                }
                                draft.push_str(&text);
                                let mut editor = Editor::default();
                                editor.edit(Key::Text(draft))?;
                                if !self.palette || self.composer.empty() {
                                    self.composer.target = self.history.turn.clone();
                                }
                                self.composer.editor = editor;
                                self.page = None;
                                self.body_focus = false;
                                self.palette = false;
                                self.palette_field = Default::default();
                                self.notice = "提示词已插入 · 编辑后按 Enter 发送".into();
                                return Ok(true);
                            }
                        }
                        if self.palette {
                            self.palette_field = Default::default();
                            self.palette = false;
                        } else if modal {
                            self.field = Editor::default();
                            self.palette = false;
                        } else {
                            self.composer.editor = Editor::default();
                            if self.composer.empty() {
                                self.composer.target = None
                            }
                        }
                        return Ok(true);
                    }
                    ensure!(!modal, "Unknown command · Ctrl-P to return");
                }
                ensure!(
                    !modal && self.page.is_none() && !self.body_focus,
                    "Close the panel to submit a draft"
                );
                if let Some(cmd) = self
                    .composer
                    .submit(self.history.turn.as_deref(), matches!(key, Key::Queue))?
                {
                    send(tx, cmd).await?
                } else {
                    self.notice = "Queued for next turn · Ctrl-P /unqueue to edit".into()
                }
            }
            edit => {
                if self.palette {
                    self.palette_field.edit(edit)?
                } else if self.modal() {
                    self.field.edit(edit)?
                } else {
                    ensure!(
                        !self.composer.locked(),
                        "Draft awaiting delivery · Ctrl-P for commands"
                    );
                    ensure!(
                        self.page.is_none() && !self.body_focus,
                        "Esc to edit · Ctrl-P for commands"
                    );
                    if self.composer.empty() {
                        self.composer.target = self.history.turn.clone();
                    }
                    self.composer.editor.edit(edit)?;
                }
            }
        }
        Ok(true)
    }
}
const HELP: &str = "Texo TUI\nPgUp/PgDn browse · Ctrl-B bottom · Tab focus · Esc back\nCtrl-T fold · /thinking ITEM · /tasks · /diff · /usage · /host\n/settings · /models · /review · /prompts · /pool\n/logs export DIR · /task status ID · /compact · /resend\nEnter send · Ctrl-J newline · Ctrl-Q queue · Ctrl-P command\n/attach PATH · /files · /remove N · /skip · /cancel · /quit";

pub async fn run(cwd: PathBuf) -> Result<()> {
    let mut exit_signals = tokio::task::JoinSet::new();
    for sig in [
        libc::SIGTERM,
        libc::SIGHUP,
        libc::SIGINT,
        libc::SIGQUIT,
        libc::SIGTSTP,
        libc::SIGUSR1,
        libc::SIGUSR2,
        libc::SIGALRM,
        libc::SIGXCPU,
        libc::SIGXFSZ,
    ] {
        let mut stream = signal(SignalKind::from_raw(sig))?;
        exit_signals.spawn(async move { stream.recv().await });
    }
    let mut child = Command::new(std::env::current_exe()?)
        .arg("--stdio")
        .args(std::env::args_os().skip(1))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .process_group(0)
        .kill_on_drop(true)
        .spawn()?;
    let mut tx = child.stdin.take().unwrap();
    let mut events = BufReader::new(child.stdout.take().unwrap()).lines();
    let terminal = Terminal::enter()?;
    let mut resize = signal(SignalKind::window_change())?;
    let mut tick = tokio::time::interval(Duration::from_millis(200));
    let mut ui = Driver::new(cwd);
    ui.view.push("Texo TUI · /help");
    ui.draw()?;
    let (keys, mut rx) = mpsc::channel(128);
    let reader = tokio::spawn(input::read_keys(input::TtyReader::open()?, keys));
    loop {
        tokio::select! {
            _ = resize.recv()=>ui.draw()?,
            _ = tick.tick(), if (ui.page==Some(Page::Pool) && ui.settings.pool_enabled) || ui.activity.countdown(std::time::Instant::now()).is_some()=>{
                if ui.page==Some(Page::Pool) {ui.overlay_text(&ui.pool.render(),false);}
                ui.draw()?;
            },
            _ = exit_signals.join_next() => break,
            event = events.next_line() => {
                let Some(line) = event? else { break };
                let event = serde_json::from_str(&line).context("Invalid panel event")?;
                ui.event(event, &mut tx).await?;
            }
            key = rx.recv(), if ui.ready => {
                let Some(key) = key else { break };
                match ui.key(key, &mut tx).await {
                    Ok(false) => break,
                    Ok(true) => {}
                    Err(error) => {ui.notice=format!("{error:#}");ui.view.push(&ui.notice);},
                }
                if rx.is_empty(){ui.draw()?;}
            }
        }
    }
    reader.abort();
    let _ = reader.await;
    drop(terminal);
    drop(tx);
    let drain = async {
        while events.next_line().await?.is_some() {}
        child.wait().await
    };
    match tokio::time::timeout(Duration::from_secs(5), drain).await {
        Ok(status) => ensure!(status?.success(), "Agent backend exited unsuccessfully"),
        Err(_) => {
            child.kill().await?;
            anyhow::bail!("Agent backend did not exit after stdin closed")
        }
    }
    Ok(())
}

#[cfg(test)]
mod presentation_tests {
    #[test]
    fn diagnostics_help_follows_packaged_edition() {
        let mut ui = super::Driver::new(".".into());
        ui.command("/help").unwrap();
        let frame = ui.frame(240, 35);
        assert_eq!(frame.contains("/logs export DIR"), crate::edition::diagnostics_enabled());
        assert!(frame.contains("/tasks") && frame.contains("/compact"));
    }

    #[test]
    fn logs_command_checks_edition_before_parsing_or_exporting() {
        let temp = tempfile::tempdir().unwrap();
        let mut ui = super::Driver::new(temp.path().to_path_buf());
        let error = ui.command("/logs").err().unwrap().to_string();
        if crate::edition::diagnostics_enabled() {
            assert!(error.contains("Use /logs export DIR"));
        } else {
            assert!(error.contains("public edition"));
        }
        let error = ui.command("/logs export report").err().unwrap().to_string();
        assert!(error.contains(if crate::edition::diagnostics_enabled() { "No active session" } else { "public edition" }));
        assert!(!temp.path().join("report").exists());
    }
    use super::*;
    use std::time::Instant;

    #[test]
    fn trailing_newline_fits_frame_with_cursor_before_it() {
        let mut ui = Driver::new(".".into());
        ui.composer.editor.edit(Key::Text("a\n".into())).unwrap();
        ui.composer.editor.edit(Key::Left).unwrap();
        let frame = ui.frame(80, 12);
        assert_eq!(frame.split('\n').count(), 12);
        assert!(frame.ends_with("a▏\n"));
    }

    #[test]
    fn rejected_task_control_preserves_detail() {
        let mut tasks = super::super::tasks::Tasks::default();
        tasks.command("/task status original").unwrap();
        assert!(tasks.command("/task stop missing").is_err());
        assert_eq!(tasks.detail.as_deref(), Some("original"));
    }

    #[test]
    fn replace_file_attribution_and_null_usage_fallback() {
        let mut ui = Driver::new(".".into());
        ui.tools.event(
            &json!({"type":"tool_completed","name":"replace_file","success":true,"call_id":"r",
            "output":json!({"ok":true,"path":"sample"}).to_string()}),
            &mut ui.view,
        );
        assert!(ui.frame(80, 12).contains("本调用修改 sample"));
        ui.usage.event(&json!({"type":"model_usage","usage":{"prompt_tokens":null,"input_tokens":12,"completion_tokens":null,"output_tokens":0}}));
        assert!(ui.usage.render().contains("input 12 · output 0"));
    }

    #[test]
    fn folded_streams_tools_plan_and_replay() {
        let mut ui = Driver::new(".".into());
        let mut observe = |e: Value| {
            if ui.history.accept(&e) {
                ui.transcript.event(&e, &mut ui.view);
                ui.tools.event(&e, &mut ui.view);
            }
            ui.frame(80, 18)
        };
        observe(json!({"type":"replay_begin"}));
        for _ in 0..2 {
            let screen = observe(
                json!({"type":"assistant_message","seq":3,"item":"answer","text":"final only"}),
            );
            assert_eq!(screen.matches("final only").count(), 1);
        }
        observe(json!({"type":"replay_end"}));
        for id in ["one", "two"] {
            assert!(
                !observe(json!({"type":"reasoning_delta","item":id,"text":"secret"}))
                    .contains("secret")
            );
        }
        assert!(!observe(json!({"type":"reasoning_message","item":"worker","agent_id":"worker","text":"leak"})).contains("worker"));
        for (event, state) in [
            ("tool_requested", "requested"),
            ("tool_started", "running"),
            ("tool_completed", "failed"),
        ] {
            let frame = observe(json!({"type":event,"call_id":"call","success":false}));
            assert!(frame.contains(state));
            assert_eq!(frame.matches("call ·").count(), 1);
        }
        let plan = |s: &str| json!({"type":"plan_updated","steps":[{"step":"verify","status":s}]});
        observe(plan("pending"));
        let frame = observe(plan("completed"));
        assert!(frame.contains("1/1"));
        assert!(!frame.contains("pending"));
        assert!(
            observe(json!({"type":"notice","message":"[in_progress] continue"}))
                .contains("in_progress · continue")
        );
        ui.transcript.toggle("one", &mut ui.view).unwrap();
        assert!(ui.frame(80, 18).contains("one · secret"));
        ui.transcript.toggle("one", &mut ui.view).unwrap();
        assert!(!ui.frame(80, 18).contains("secret"));
    }
    #[test]
    fn snapshots_usage_and_retries() {
        let mut ui = Driver::new(".".into());
        ui.tasks.event(&json!({"type":"subagent_started","parent_call":"p","agent_id":"same","task":"inspect"}));
        ui.tasks.event(&json!({"type":"notice","tasks":{"tasks":[{"id":"same","state":"exited","last_message":"done"}]}}));
        ui.tasks.event(&json!({"type":"subagent_completed","parent_call":"p","agent_id":"same","result":{"ok":true}}));
        ui.open(Page::Tasks).unwrap();
        let frame = ui.frame(80, 18);
        assert!(frame.contains("Foreground p/same") && frame.contains("completed"));
        assert!(frame.contains("Background same · exited"));
        ui.usage
            .event(&json!({"type":"model_usage","usage":{"input_tokens":0}}));
        ui.open(Page::Usage).unwrap();
        assert!(ui.frame(80, 18).contains("input 0 · output 未提供"));
        let now = Instant::now();
        ui.activity.event(
            &json!({"type":"model_activity","phase":"retrying","next_attempt":2,"delay_ms":3200}),
            now,
            true,
        );
        assert_eq!(
            ui.activity.countdown(now + Duration::from_secs(2)).unwrap(),
            "Retry 1 · 1.2s"
        );
        ui.activity.event(
            &json!({"type":"model_activity","phase":"waiting"}),
            now,
            true,
        );
        assert!(ui.activity.countdown(now).is_none());
    }
    #[test]
    fn host_status_and_compaction_keep_their_source() {
        let mut ui = Driver::new(".".into());
        ui.host.update(&json!({"browser":{"connected":true,"executable":false},"computer":{"connected":true,"executable":true}}));
        ui.open(Page::Host).unwrap();
        let frame = ui.frame(60, 12);
        assert!(
            frame.contains("computer · 已连接 · 可用")
                && frame.contains("browser · 已连接 · 不可执行")
        );
        let now = Instant::now();
        for (end, label) in [
            ("turn_failed", "turn_failed · 压缩"),
            ("turn_cancelled", "turn_cancelled · 压缩"),
            ("context_compacted", "压缩完成"),
        ] {
            assert_eq!(
                ui.activity
                    .event(&json!({"type":"compaction_started"}), now, true)
                    .as_deref(),
                Some("压缩进行中")
            );
            assert!(
                ui.activity
                    .event(&json!({"type":end}), now, true)
                    .unwrap()
                    .contains(label)
            );
        }
    }
    #[test]
    fn narrow_wide_round_trip_preserves_focus_and_anchor() {
        let mut ui = Driver::new(".".into());
        for i in 0..30 {
            ui.view
                .push(&format!("{i} · 中文长行{}", "甲乙".repeat(20)));
        }
        ui.body_focus = true;
        ui.composer
            .editor
            .edit(Key::Text("保留 draft".into()))
            .unwrap();
        ui.view.page(true, 44, 7);
        let first = ui.frame(44, 10).lines().next().unwrap().to_owned();
        ui.view.push("arrived later");
        ui.frame(18, 8);
        let wide = ui.frame(44, 10);
        assert_eq!(wide.lines().next().unwrap(), first);
        assert!(
            wide.contains("[history") && wide.contains("保留 draft") && wide.contains("1 unread")
        );
        ui.view.bottom();
        assert!(ui.frame(44, 10).contains("arrived later"));
    }
}
