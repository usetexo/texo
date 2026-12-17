//! Internal shell launcher for terminal Agents. No prompt, echoed command or
//! idle shell is exposed: the shell waits for the foreground job and exits with
//! its status. Stream/app-server protocols keep their existing direct launch.
use std::path::Path;

fn name(shell: &str) -> &str {
    Path::new(shell)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("")
}

pub(crate) fn is_shell(program: &str) -> bool {
    matches!(
        name(program),
        "sh" | "bash" | "zsh" | "dash" | "ksh" | "fish" | "csh" | "tcsh" | "nu"
    )
}

pub(crate) fn argv(command: &[String], login: bool) -> Vec<String> {
    for_shell(&texo_proto::login_shell(), command, login)
}

fn for_shell(shell: &str, command: &[String], login: bool) -> Vec<String> {
    // Unsupported command languages still get a shell parent, using POSIX sh.
    let shell = if matches!(name(shell), "sh" | "bash" | "zsh" | "dash" | "ksh" | "fish") {
        shell
    } else {
        "/bin/sh"
    };
    let mut argv = vec![shell.to_owned()];
    if login {
        argv.extend(["-l".into(), "-i".into()]);
    } else if name(shell) == "zsh" {
        // Noninteractive zsh creates a job group but does not give it the TTY.
        // The login environment is already resolved: enable job control without
        // rerunning user interactive configuration or showing a prompt.
        argv.extend(["-f".into(), "-i".into()]);
    } else if name(shell) == "fish" {
        argv.extend(["--no-config".into(), "-i".into()]);
    }
    argv.push("-c".into());
    let script_index = argv.len();
    if name(shell) == "fish" {
        argv.push(
            "status job-control full\n$argv\nexec /bin/sh -c 'exit \"$1\"' texo-agent-exit $status"
                .into(),
        );
        // Fish keeps the first argument after -c in $argv; POSIX shells use $0.
    } else {
        // Job control makes the Agent the PTY's foreground process group. The
        // status handoff prevents shells from tail-execing away the parent.
        // Exec only after the Agent exits, so login shells do not print logout
        // or run logout scripts that the previous exec launch also skipped.
        argv.push("set -m\n\"$@\"\n_texo_agent_exit=$?\nexec /bin/sh -c 'exit \"$1\"' texo-agent-exit \"$_texo_agent_exit\"".into());
        argv.push("texo-agent".into());
    }
    argv[script_index] = crate::cli_path::after_startup(shell, &argv[script_index]);
    argv.extend_from_slice(command);
    argv
}

#[cfg(test)]
mod tests {
    use super::*;
    use portable_pty::{CommandBuilder, PtySize, native_pty_system};
    use std::io::Read;

    #[test]
    fn foreground_agent_keeps_a_shell_parent_without_a_prompt_and_preserves_arguments_and_exit() {
        for shell in ["/bin/sh", "/bin/bash", "/bin/zsh"] {
            if !Path::new(shell).exists() {
                continue;
            }
            let agent = [
                "/bin/sh",
                "-c",
                "printf 'parent=%s\\n' \"$PPID\"; printf '<%s>\\n' \"$@\"; exit 23",
                "agent",
                "a b",
                "it's",
                "$(echo INJECTED);\nnext",
            ];
            for login in [false, true] {
                let argv = for_shell(shell, &agent.map(str::to_owned), login);
                let pair = native_pty_system().openpty(PtySize::default()).unwrap();
                let mut cmd = CommandBuilder::new(&argv[0]);
                cmd.args(&argv[1..]);
                // zsh still reads .zshenv in noninteractive mode; isolate user config.
                let root = tempfile::tempdir().unwrap();
                cmd.env("ZDOTDIR", root.path());
                cmd.env("HOME", root.path());
                let mut child = pair.slave.spawn_command(cmd).unwrap();
                drop(pair.slave);
                let mut output = String::new();
                let _ = pair
                    .master
                    .try_clone_reader()
                    .unwrap()
                    .read_to_string(&mut output);
                assert_eq!(child.wait().unwrap().exit_code(), 23, "{shell}: {output}");
                let expected = format!(
                    "parent={}\r\n<a b>\r\n<it's>\r\n<$(echo INJECTED);\r\nnext>\r\n",
                    child.process_id().unwrap()
                );
                assert_eq!(
                    output, expected,
                    "{shell}: no prompt/command echo; arguments are literal; shell stays parent"
                );
            }
        }
    }
}
