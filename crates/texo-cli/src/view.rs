//!
//!

use texo_proto::{Session, SessionKind, SessionState};

fn marker(state: &SessionState) -> &'static str {
    match state {
        SessionState::Waiting { .. } => "●",
        SessionState::Busy { .. } => "◐",
        SessionState::Idle | SessionState::Scheduled { .. } => "○",
        SessionState::Exited { code: 0 } => "·",
        SessionState::Exited { .. } => "✗",
    }
}

// Persisted state reasons remain stable on the wire; translate only their CLI display.
fn state_detail(value: &str) -> String {
    match value {
        texo_proto::REVIEW_PENDING_REASON => "View result".into(),
        texo_proto::model::STOPPED_REASON => "Stopped".into(),
        texo_proto::BACKGROUND_WORK => "Background work".into(),
        texo_proto::model::ONGOING_SUSPENDED => "Ongoing task paused".into(),
        "出错停了" => "Stopped with an error".into(),
        other => other.strip_prefix("要批 ")
            .map(|tool| format!("Approval required for {tool}"))
            .unwrap_or_else(|| other.into()),
    }
}

fn describe(state: &SessionState) -> String {
    match state {
        SessionState::Waiting { why: Some(why) } => format!("Waiting for you: {}", state_detail(why)),
        SessionState::Waiting { why: None } => "Waiting for you".into(),
        SessionState::Busy { what: Some(what) } => state_detail(what),
        SessionState::Busy { what: None } => "Running".into(),
        SessionState::Idle => String::new(),
        SessionState::Scheduled { .. } => "Waiting for scheduled wakeup".into(),
        SessionState::Exited { code: 0 } => "Finished".into(),
        SessionState::Exited { code } => format!("Exited ({code})"),
    }
}

fn kind_hint(kind: &SessionKind) -> &'static str {
    match kind {
        SessionKind::Terminal { .. } => "",
        SessionKind::Web { .. } => "🌐 ",
        SessionKind::File { .. } => "📄 ",
        SessionKind::Page { .. } => "▤ ",
        SessionKind::AgentStream { .. } => "⇄ ",
    }
}

fn archive_hint(session: &Session) -> &'static str {
    if session.archived { "[Archived] " } else { "" }
}

pub fn render(sessions: &[Session]) -> String {
    if sessions.is_empty() {
        return "No sessions yet. Try texo new -- claude\n".into();
    }

    let mut ordered: Vec<&Session> = sessions.iter().collect();
    ordered.sort_by_key(|s| s.created_at);

    let mut out = String::new();
    for s in ordered {
        let desc = describe(&s.state);
        let line = format!(
            "{} {}  {}{}{}",
            marker(&s.state),
            s.id,
            archive_hint(s),
            kind_hint(&s.kind),
            s.display_name()
        );
        if desc.is_empty() {
            out.push_str(&format!("{line}\n"));
        } else {
            out.push_str(&format!("{line:<30}{desc}\n"));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use texo_proto::{Liveness, SessionId};

    use super::*;

    fn session(id: &str, title: &str, state: SessionState) -> Session {
        Session {
            creation: None,
            id: SessionId::from_raw(id),
            kind: SessionKind::Terminal {
                command: vec![title.into()],
                cwd: PathBuf::from("/tmp"),
                env: vec![],
                login: false,
                tmux: false,
            },
            title: title.into(),
            archived: false,
            foreground: None,
            shell_commands: Vec::new(),
            program_records: vec![],
            terminal_reports: false,
            renamed: false,
            content_title: None,
            task: None,
            state,
            liveness: Liveness::Restorable,
            created_at: 0,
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
    fn persisted_reasons_are_translated_only_for_human_display() {
        for (reason, expected) in [
            (texo_proto::REVIEW_PENDING_REASON, "View result"),
            (texo_proto::model::STOPPED_REASON, "Stopped"),
            (texo_proto::BACKGROUND_WORK, "Background work"),
            (texo_proto::model::ONGOING_SUSPENDED, "Ongoing task paused"),
        ] {
            let state = SessionState::Waiting { why: Some(reason.into()) };
            let original = serde_json::to_string(&state).unwrap();
            assert_eq!(describe(&state), format!("Waiting for you: {expected}"));
            assert_eq!(serde_json::to_string(&state).unwrap(), original);
        }
        assert_eq!(state_detail("用户输入"), "用户输入");
    }

    #[test]
    fn an_empty_workspace_says_what_to_do_next() {
        let out = render(&[]);
        assert!(out.contains("texo new"), "空状态该给下一步提示：{out}");
    }

    #[test]
    fn a_session_waiting_for_you_is_marked_and_explained() {
        let out = render(&[session(
            "aaaaaa",
            "claude",
            SessionState::Waiting {
                why: Some("批权限".into()),
            },
        )]);
        assert!(out.contains('●'), "在等你的会话要有醒目标记：{out}");
        assert!(out.contains("批权限"), "该说清在等什么：{out}");
    }

    #[test]
    fn scheduled_work_does_not_ask_the_user_for_attention() {
        let out = render(&[session("aaaaaa", "ongoing", SessionState::Scheduled {
            next_at_ms: Some(123456), interval_seconds: Some(240),
        })]);
        assert!(out.contains('○') && out.contains("Waiting for scheduled wakeup"), "{out}");
        assert!(!out.contains('●') && !out.contains("Waiting for you"), "{out}");
    }

    #[test]
    fn a_failed_session_is_distinguishable_from_a_clean_exit() {
        let out = render(&[
            session("aaaaaa", "ok", SessionState::Exited { code: 0 }),
            session("bbbbbb", "bad", SessionState::Exited { code: 1 }),
        ]);
        assert!(out.contains('✗'), "失败的会话要有区别于正常结束的标记：{out}");
        assert!(out.contains("Exited (1)"), "该带上退出码：{out}");
    }

    #[test]
    fn the_listing_shows_the_same_name_the_gui_does() {
        let mut s = session("aaaaaa", "bash", SessionState::Idle);
        s.content_title = Some("改登录页".into());
        let out = render(&[s]);
        assert!(out.contains("改登录页"), "该显示程序自己设的标题：{out}");
    }

    #[test]
    fn sessions_are_listed_oldest_first() {
        let mut a = session("aaaaaa", "old", SessionState::Idle);
        a.created_at = 100;
        let mut b = session("bbbbbb", "new", SessionState::Idle);
        b.created_at = 200;
        let out = render(&[b, a]);
        assert!(out.find("old").unwrap() < out.find("new").unwrap());
    }

    #[test]
    fn archived_sessions_are_called_out() {
        let mut archived = session("aaaaaa", "claude", SessionState::Exited { code: 0 });
        archived.archived = true;
        assert!(render(&[archived]).contains("[Archived]"));
    }
}
