//! `texo attach` on a panel session whose runtime keeps an official TUI.
//!
//! The TUI lives on the runtime's own machine (Claude Code inside a private tmux,
//! see `claude_tmux_app`). Locally this terminal runs the runtime's attach command
//! directly. For a session on a remote that command has to run over there, so a
//! hidden helper terminal session on that machine runs it — marked with
//! [`TUI_VIEW_ENV`] so every list hides it — and this terminal attaches to the
//! helper the ordinary way. Live helpers are reused; dead ones are closed.
//!
//! Anything unexpected (broker down, unknown prefix, a plain panel) means "not a
//! TUI view": the caller falls back to the ordinary attach, which needs no broker.

use anyhow::{Context, Result, bail};
use texo_proto::agent_session::{TUI_VIEW_ENV, tui_view_command};
use texo_proto::broker::{Request, Resolved, Response, resolve_prefix};
use texo_proto::{Liveness, Session, SessionId, SessionKind, SessionState};

/// Opens the official TUI behind `prefix`. `Ok(false)` = not a TUI-view session.
pub async fn open(at: Option<&str>, prefix: &str, detach_key: bool) -> Result<bool> {
    let Ok(mut client) = crate::broker(at).await else { return Ok(false) };
    let Ok(Response::Sessions { sessions }) =
        client.request(Request::ListSessions { include_archived: false }).await
    else {
        return Ok(false);
    };
    let Resolved::One(panel) = resolve_prefix(&sessions, prefix) else { return Ok(false) };
    let SessionKind::AgentStream { command, cwd, .. } = &panel.kind else { return Ok(false) };
    let Some(mut view) = tui_view_command(command, panel.id.as_str()) else { return Ok(false) };
    let (panel, cwd) = (panel.clone(), cwd.clone());
    let Some(remote) = at else {
        // A bare `texo` was resolved through the session's login shell; here use
        // this very binary, which talks to the same TEXO_HOME.
        if !view[0].contains('/') {
            view[0] = std::env::current_exe()?.display().to_string();
        }
        eprintln!("[texo] Attached to the official terminal UI; press Ctrl-\\ to detach and leave the session running");
        use std::os::unix::process::CommandExt;
        let error = std::process::Command::new(&view[0]).args(&view[1..]).exec();
        return Err(error).with_context(|| format!("Failed to start {}", view[0]));
    };
    let helper = match reusable(&sessions, &panel.id) {
        Some(id) => id,
        None => create(&mut client, &sessions, &panel, view, cwd).await?,
    };
    eprintln!("[texo] Attached to the official terminal UI; press Ctrl-\\ to detach and leave the session running");
    crate::attach::run(crate::attach::Options {
        id_prefix: helper.to_string(),
        detach_key,
        remote: Some(remote.to_string()),
    })
    .await?;
    Ok(true)
}

fn helpers<'a>(sessions: &'a [Session], panel: &'a SessionId) -> impl Iterator<Item = &'a Session> {
    sessions.iter().filter(move |s| s.parent.as_ref() == Some(panel) && s.is_tui_view())
}

fn alive(session: &Session) -> bool {
    !session.archived
        && matches!(session.liveness, Liveness::Hosted { .. })
        && !matches!(session.state, SessionState::Exited { .. })
}

fn reusable(sessions: &[Session], panel: &SessionId) -> Option<SessionId> {
    helpers(sessions, panel).find(|s| alive(s)).map(|s| s.id.clone())
}

async fn create(
    client: &mut crate::client::Client,
    sessions: &[Session],
    panel: &Session,
    view: Vec<String>,
    cwd: std::path::PathBuf,
) -> Result<SessionId> {
    // Old helpers whose tmux client already ended: drop their records instead of
    // letting hidden dead sessions pile up.
    for dead in helpers(sessions, &panel.id).filter(|s| !alive(s)) {
        let _ = client.request(Request::CloseSession { session: dead.id.clone() }).await;
    }
    // A bare `texo` came from the panel's own login-shell PATH; resolve it the
    // same way there. An absolute path runs directly.
    let login = !view[0].contains('/');
    let request = crate::CreationOptions::default()
        .prepare(
            client,
            Request::CreateSession {
                kind: SessionKind::Terminal {
                    command: view,
                    cwd,
                    env: vec![(TUI_VIEW_ENV.into(), panel.id.to_string())],
                    login,
                    tmux: false,
                },
                title: Some(format!("{} · Terminal", panel.title)),
                parent: Some(panel.id.clone()),
            },
        )
        .await?;
    let Response::Session { session } = client.request(request).await? else {
        bail!("Broker did not create the terminal view");
    };
    Ok(session.id)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session(id: &str, kind: SessionKind, parent: Option<&str>) -> Session {
        Session {
            creation: None,
            id: SessionId::from_raw(id),
            kind,
            title: id.into(),
            archived: false,
            foreground: None,
            shell_commands: Vec::new(),
            program_records: vec![],
            terminal_reports: false,
            renamed: false,
            content_title: None,
            task: None,
            state: SessionState::Idle,
            liveness: Liveness::Hosted { socket: "/tmp/s".into(), pid: 1, admission: None },
            created_at: 0,
            snapshot: None,
            parent: parent.map(SessionId::from_raw),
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
    fn reuses_a_live_helper_and_ignores_dead_or_foreign_ones() {
        let marker = |of: &str| vec![(TUI_VIEW_ENV.to_string(), of.to_string())];
        let term = |env| SessionKind::Terminal { command: vec!["texo".into()], cwd: "/".into(), env, login: false, tmux: false };
        let mut dead = session("dead", term(marker("p1")), Some("p1"));
        dead.state = SessionState::Exited { code: 0 };
        let live = session("live", term(marker("p1")), Some("p1"));
        let other = session("other", term(marker("p2")), Some("p2"));
        let plain = session("plain", term(vec![]), Some("p1"));
        let panel = SessionId::from_raw("p1".to_string());
        assert_eq!(reusable(&[dead.clone(), other.clone(), plain.clone()], &panel), None);
        assert_eq!(reusable(&[dead, other, plain, live], &panel).map(|s| s.to_string()), Some("live".into()));
    }
}
