//!
//!
//!

use std::collections::HashMap;
use std::process::Command;

const SHELL_MARK: &str = "/.claude/shell-snapshots/snapshot-";

const MAX_DEPTH: usize = 16;

///
pub fn agent_still_working() -> bool {
    let table = match process_table() {
        Some(table) => table,
        None => return false,
    };
    still_working_in(&table, std::process::id())
}

struct Proc {
    ppid: u32,
    zombie: bool,
    command: String,
}

fn process_table() -> Option<HashMap<u32, Proc>> {
    let out = Command::new("/bin/ps")
        .args(["-axww", "-o", "pid=,ppid=,stat=,command="])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let mut table = HashMap::new();
    for line in text.lines() {
        let mut it = line.split_whitespace();
        let (Some(pid), Some(ppid), Some(stat)) = (it.next(), it.next(), it.next()) else {
            continue;
        };
        let (Ok(pid), Ok(ppid)) = (pid.parse(), ppid.parse()) else {
            continue;
        };
        let Some(command) = skip_fields(line, 3) else {
            continue;
        };
        table.insert(
            pid,
            Proc {
                ppid,
                zombie: stat.starts_with('Z'),
                command: command.to_string(),
            },
        );
    }
    (!table.is_empty()).then_some(table)
}

fn skip_fields(line: &str, n: usize) -> Option<&str> {
    let mut rest = line.trim_start();
    for _ in 0..n {
        let end = rest.find(char::is_whitespace)?;
        rest = rest[end..].trim_start();
    }
    Some(rest)
}

fn still_working_in(table: &HashMap<u32, Proc>, self_pid: u32) -> bool {
    let mut chain = Vec::new();
    let mut cursor = self_pid;
    let mut agent = None;
    for _ in 0..MAX_DEPTH {
        let Some(proc) = table.get(&cursor) else {
            break;
        };
        chain.push(cursor);
        if is_agent(&proc.command) {
            agent = Some(cursor);
            break;
        }
        if proc.ppid <= 1 {
            break;
        }
        cursor = proc.ppid;
    }
    let Some(agent) = agent else { return false };

    table.iter().any(|(pid, proc)| {
        proc.ppid == agent
            && !proc.zombie
            && !chain.contains(pid)
            && proc.command.contains(SHELL_MARK)
    })
}

///
fn is_agent(command: &str) -> bool {
    command
        .split_whitespace()
        .next()
        .and_then(|argv0| argv0.rsplit('/').next())
        .is_some_and(|name| name == "claude")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn table(rows: &[(u32, u32, &str, &str)]) -> HashMap<u32, Proc> {
        rows.iter()
            .map(|&(pid, ppid, stat, command)| {
                (
                    pid,
                    Proc {
                        ppid,
                        zombie: stat.starts_with('Z'),
                        command: command.into(),
                    },
                )
            })
            .collect()
    }

    fn scene(bg_stat: &str) -> HashMap<u32, Proc> {
        table(&[
            (
                100,
                1,
                "Ss",
                "/Applications/Texo.app/Contents/MacOS/texo-session --id ef3e37 -- claude",
            ),
            (200, 100, "S", "claude"),
            (
                300,
                200,
                "Ss",
                "/bin/zsh -c /Applications/Texo.app/Contents/MacOS/texo hook --agent claude # texo-hook",
            ),
            (
                301,
                300,
                "S",
                "/Applications/Texo.app/Contents/MacOS/texo hook --agent claude",
            ),
            (
                400,
                200,
                bg_stat,
                "/bin/zsh -c source /Users/demo/.claude/shell-snapshots/snapshot-zsh-1786467375211-kicklt.sh && eval 'sleep 600'",
            ),
        ])
    }

    #[test]
    fn command_column_keeps_its_spaces() {
        assert_eq!(
            skip_fields("  400   200 Ss   /bin/zsh -c source x.sh && eval 'y'", 3),
            Some("/bin/zsh -c source x.sh && eval 'y'")
        );
    }

    #[test]
    fn background_shell_counts_as_working() {
        assert!(still_working_in(&scene("Ss"), 301));
    }

    #[test]
    fn hook_does_not_count_itself() {
        let mut t = scene("Ss");
        t.remove(&400);
        assert!(!still_working_in(&t, 301));
    }

    #[test]
    fn zombie_shell_does_not_count() {
        assert!(!still_working_in(&scene("Z"), 301));
    }

    #[test]
    fn only_direct_children_count() {
        let mut t = scene("Ss");
        t.remove(&400);
        t.insert(
            500,
            Proc {
                ppid: 400,
                zombie: false,
                command: "/bin/zsh /tmp/probe.sh".into(),
            },
        );
        assert!(!still_working_in(&t, 301));
    }

    #[test]
    fn no_agent_ancestor_means_not_working() {
        let t = table(&[(700, 1, "Ss", "/bin/zsh"), (701, 700, "S", "texo hook")]);
        assert!(!still_working_in(&t, 701));
    }

    #[test]
    fn agent_is_matched_by_argv0_only() {
        assert!(is_agent("claude"));
        assert!(is_agent("/usr/local/bin/claude --resume=x"));
        assert!(!is_agent(
            "/Applications/Texo.app/Contents/MacOS/texo hook --agent claude"
        ));
        assert!(!is_agent("/bin/zsh -c texo hook --agent claude # texo-hook"));
    }
}
