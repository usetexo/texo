//! Only the root interactive shell writes the active record. PTY output (including
//! OSC history), synced session metadata and terminal input are never executable.
use super::*;
use std::path::Path;
use texo_proto::model::ShellCommand;

fn active(bytes: &[u8], created: u64) -> Option<ShellCommand> {
    let mut fields = std::str::from_utf8(bytes).ok()?.split('\0');
    if fields.next()?.parse::<u64>().ok()? != created {
        return None;
    }
    let record = ShellCommand {
        cwd: fields.next()?.into(),
        command: fields.next()?.to_owned(),
        started_at: 0,
    };
    let valid = if record.command.is_empty() {
        record.valid_cwd()
    } else {
        record.valid()
    };
    (fields.next()?.is_empty() && fields.next().is_none() && valid).then_some(record)
}

// Accept one literal foreground invocation. Never evaluate history as shell code.
// The one-shot environment holds one field per line, including empty arguments.
fn payload(record: &ShellCommand, agent: Option<&texo_proto::AgentSession>) -> Option<String> {
    let line = &record.command;
    if line.contains([
        '\n', ';', '|', '&', '<', '>', '(', ')', '$', '`', '*', '?', '[', '{', '~', '!', '#',
    ]) {
        return None;
    }
    let mut argv = shlex::split(line)?;
    let program = argv.first()?;
    if program.is_empty() || program.contains('=') || program.starts_with('-') {
        return None;
    }
    let name = Path::new(program).file_name()?.to_str()?;
    if matches!(
        name,
        "exit"
            | "logout"
            | "exec"
            | "eval"
            | "source"
            | "."
            | "return"
            | "fg"
            | "bg"
            | "sudo"
            | "rm"
            | "rmdir"
            | "shutdown"
            | "reboot"
    ) {
        return None;
    }
    // An explicit resume already selects a conversation. Never resubmit a
    // positional prompt or turn a non-interactive Agent request into a new turn.
    if matches!(name, "claude" | "codex") && argv.len() > 1 {
        let option = if name == "claude" {
            "--resume"
        } else {
            "resume"
        };
        if argv.len() != 3 || argv[1] != option || !texo_proto::model::valid_agent_id(&argv[2]) {
            return None;
        }
    }
    if let Some(agent) = agent
        && argv.len() == 1
        && texo_proto::model::valid_agent_id(&agent.id)
        && let Some(mut resume) = agent.tool.resume_argv(&agent.id)
        && resume[0] == name
        && agent.cwd.canonicalize().ok()? == record.cwd.canonicalize().ok()?
    {
        resume[0] = program.clone();
        argv = resume;
    }
    Some(
        [vec![record.cwd.to_str()?.to_owned(), line.clone()], argv]
            .concat()
            .join("\n"),
    )
}

impl Broker {
    // A previous Agent may not have emitted SessionEnd. Only trust an ID
    // acknowledged since this particular foreground command began.
    pub(super) fn note_shell_agent(&self, session: &SessionId, id: &str) {
        let Some(root) = self.state_path.parent() else {
            return;
        };
        let path = texo_proto::paths::session_tmp_dir_in(root, session.as_str())
            .join("shell-integration/active.agent");
        if !std::fs::symlink_metadata(&path).is_ok_and(|m| m.is_file() && m.len() <= 128) {
            return;
        }
        if std::fs::read(&path).is_ok_and(|old| old != id.as_bytes()) {
            let _ = std::fs::write(path, id);
        }
    }

    pub(super) fn restart_plan(&self, session: &Session) -> Result<(SessionKind, Option<String>)> {
        let root = self
            .state_path
            .parent()
            .context("missing state directory")?;
        if session.is_shell_session()
            && matches!(session.kind, SessionKind::Terminal { tmux: false, .. })
        {
            let path = texo_proto::paths::session_tmp_dir_in(root, session.id.as_str())
                .join("shell-integration/active");
            // Older shells have no marker at all. Retain their existing exact-ID path.
            let meta = std::fs::symlink_metadata(&path);
            if !matches!(&meta, Err(e) if e.kind() == std::io::ErrorKind::NotFound) {
                let mut kind = session.kind.clone();
                let exit = texo_proto::paths::session_exit_in(&root.join("run"), &session.id);
                let mut restore = None;
                if let SessionKind::Terminal { cwd, .. } = &mut kind {
                    if !cwd.is_dir() {
                        cwd.clear();
                    }
                    if matches!(std::fs::symlink_metadata(exit), Err(e) if e.kind() == std::io::ErrorKind::NotFound)
                        && meta.is_ok_and(|m| m.is_file() && m.len() <= 12312)
                        && let Ok(bytes) = std::fs::read(&path)
                        && let Some(record) = active(&bytes, session.created_at)
                        && record.cwd.is_dir()
                    {
                        let agent = session.agent.as_ref().filter(|agent| {
                            let marker = path.with_extension("agent");
                            std::fs::symlink_metadata(&marker)
                                .is_ok_and(|m| m.is_file() && m.len() == agent.id.len() as u64)
                                && std::fs::read(marker).is_ok_and(|id| id == agent.id.as_bytes())
                        });
                        restore = payload(&record, agent);
                        *cwd = record.cwd;
                    }
                }
                return Ok((kind, restore));
            }
        }
        Ok((Self::resume_kind(session)?, None))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn active_is_bounded_complete_and_specific_to_this_tab_incarnation() {
        for bad in [
            b"".as_slice(),
            b"5\0/tmp\0claude",
            b"4\0/tmp\0claude\0",
            b"5\0.\0claude\0",
            b"5\0/tmp\0a\0b\0",
        ] {
            assert!(active(bad, 5).is_none());
        }
        let idle = active(b"5\0/tmp\0\0", 5).unwrap();
        assert_eq!(idle.cwd, Path::new("/tmp"));
        assert!(payload(&idle, None).is_none());
        let mut r = active(b"5\0/tmp\0python 'my server.py' --port 8000\0", 5).unwrap();
        assert!(
            payload(&r, None)
                .unwrap()
                .ends_with("\npython\nmy server.py\n--port\n8000")
        );
        for cmd in [
            "exit",
            "sudo reboot",
            "rm -rf x",
            "echo $(whoami)",
            "echo a; echo b",
            "a && b",
            "a | b",
            "a > b",
            "echo \nfoo",
            "a &",
            "FOO=1 a",
            "claude -p repeat",
            "codex exec repeat",
        ] {
            r.command = cmd.into();
            assert!(payload(&r, None).is_none(), "{cmd}");
        }
    }

    #[test]
    fn resume_only_matching_agent_and_directory() {
        let mut r = active(b"5\0/tmp\0claude\0", 5).unwrap();
        let mut agent = texo_proto::AgentSession {
            tool: texo_proto::AgentTool::Claude,
            cwd: "/tmp".into(),
            id: "abc-123".into(),
        };
        assert_eq!(
            payload(&r, Some(&agent)).unwrap(),
            "/tmp\nclaude\nclaude\n--resume\nabc-123"
        );
        r.command = "codex".into();
        assert_eq!(payload(&r, Some(&agent)), payload(&r, None));
        agent.tool = texo_proto::AgentTool::Codex;
        assert!(
            payload(&r, Some(&agent))
                .unwrap()
                .ends_with("\ncodex\nresume\nabc-123")
        );
        agent.cwd = "/".into();
        assert_eq!(payload(&r, Some(&agent)), payload(&r, None));
    }
}
