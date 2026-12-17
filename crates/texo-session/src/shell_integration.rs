//! Per-tab interactive shell hooks. Never modify the user's startup files.
use anyhow::Result;
use std::path::Path;
use texo_proto::{SessionId, paths, sh_quote};

pub fn prepare(
    id: &SessionId,
    argv: &mut Vec<String>,
    env: &mut Vec<(String, String)>,
) -> Result<()> {
    let dir = paths::session_tmp_dir(id.as_str()).join("shell-integration");
    prepare_at(&dir, argv, env)
}

fn prepare_at(dir: &Path, argv: &mut Vec<String>, env: &mut Vec<(String, String)>) -> Result<()> {
    let Some(program) = argv.first() else {
        return Ok(());
    };
    let shell = Path::new(program)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    if !matches!(shell, "zsh" | "bash")
        || argv
            .iter()
            .skip(1)
            .any(|s| !matches!(s.as_str(), "-l" | "-i" | "-il" | "-li" | "--login"))
    {
        return Ok(());
    }
    std::fs::create_dir_all(dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&dir, std::fs::Permissions::from_mode(0o700))?;
    }
    env.push(("TEXO_SHELL_FILL_FILE".into(), dir.join("fill-command").to_string_lossy().into_owned()));
    let _ = std::fs::remove_file(dir.join("fill-command"));
    let common = dir.join("command.sh");
    std::fs::write(&common, include_str!("shell-integration/command.sh"))?;
    // Consume before starting the shell. A failed bootstrap cannot replay an
    // older run on the next restart. New commands re-arm the record themselves.
    let active = dir.join("active");
    for file in [&active, &active.with_extension("agent")] {
        let _ = std::fs::remove_file(file);
        std::fs::File::create_new(file)?;
    }
    let created = std::env::var("TEXO_SHELL_CREATED").ok()
        .and_then(|v| v.parse::<u64>().ok()).unwrap_or_default();
    let init = format!("_texo_active={}\n_texo_created={created}\n", sh_quote(&active.to_string_lossy()));
    let handoff = dir.join("restart");
    let _ = std::fs::remove_file(&handoff);
    let resume = if let Ok(data) = std::env::var("TEXO_SHELL_RESTART") {
        use std::io::Write;
        let mut file = std::fs::File::create_new(&handoff)?;
        writeln!(file, "{data}")?;
        format!("_texo_resume {}\n", sh_quote(&handoff.to_string_lossy()))
    } else {
        String::new()
    };
    let init = init + &interactive_agents(dir);
    let source = crate::cli_path::after_startup(shell, &format!(". {}\n", sh_quote(&common.to_string_lossy())));
    if shell == "zsh" {
        let original = env
            .iter()
            .rev()
            .find(|(k, _)| k == "ZDOTDIR")
            .map(|(_, v)| v.clone())
            .or_else(|| std::env::var("ZDOTDIR").ok());
        let original_dir = original.clone().unwrap_or_else(|| {
            env.iter()
                .rev()
                .find(|(k, _)| k == "HOME")
                .map(|(_, v)| v.clone())
                .or_else(|| std::env::var("HOME").ok())
                .unwrap_or_default()
        });
        let wrapper = sh_quote(&dir.to_string_lossy());
        for name in [".zshenv", ".zprofile", ".zshrc"] {
            let mut script = if name == ".zshenv" {
                format!(
                    "typeset -g _texo_user_zdotdir={}\ntypeset -g _texo_zdotdir_set={}\n",
                    sh_quote(&original_dir),
                    if original.is_some() { "1" } else { "0" }
                )
            } else {
                String::new()
            };
            script.push_str(&format!("ZDOTDIR=$_texo_user_zdotdir\n[[ ! -r \"$ZDOTDIR/{name}\" ]] || source \"$ZDOTDIR/{name}\"\n_texo_user_zdotdir=${{ZDOTDIR:-$HOME}}\n"));
            if name == ".zshrc" {
                script.push_str(&init);
                script.push_str(&source);
                script.push_str(include_str!("shell-integration/zsh.sh"));
                script.push_str("\nif [[ $_texo_zdotdir_set == 0 && $_texo_user_zdotdir == $HOME ]]; then unset ZDOTDIR; else export ZDOTDIR=$_texo_user_zdotdir; fi\n");
                script.push_str(&resume);
            } else {
                script.push_str(&format!("export ZDOTDIR={wrapper}\n"));
            }
            std::fs::write(dir.join(name), script)?;
        }
        env.push(("ZDOTDIR".into(), dir.to_string_lossy().into_owned()));
    } else {
        // Keep the exact argv, including Bash login/logout behavior. The inherited
        // prompt hook bootstraps once after startup files; a user override wins.
        let bootstrap = dir.join("bash-bootstrap");
        let entry = format!(". {}", sh_quote(&bootstrap.to_string_lossy()));
        let inherited = env
            .iter()
            .rev()
            .find(|(k, _)| k == "PROMPT_COMMAND")
            .map(|(_, v)| v.clone())
            .or_else(|| std::env::var("PROMPT_COMMAND").ok())
            .unwrap_or_default();
        let script = format!(
            "if [[ ${{_texo_bash_hook_loaded-}} != 1 ]]; then\n_texo_bash_hook_loaded=1\n_texo_bootstrap={}\nfor _texo_i in \"${{!PROMPT_COMMAND[@]}}\"; do PROMPT_COMMAND[$_texo_i]=${{PROMPT_COMMAND[$_texo_i]//\"$_texo_bootstrap\"/:}}; done\nunset _texo_i _texo_bootstrap\n{init}{}{}\n{resume}fi\n",
            sh_quote(&entry),
            source,
            include_str!("shell-integration/bash.sh")
        );
        std::fs::write(&bootstrap, script)?;
        env.push((
            "PROMPT_COMMAND".into(),
            if inherited.is_empty() {
                entry
            } else {
                format!("{entry}; {inherited}")
            },
        ));
    }
    Ok(())
}

// A plain "claude" typed into an existing tab bypasses build_command's Agent
// path. Reuse the same metadata hooks for bare interactive starts and exact
// resumes, without replacing aliases, functions or custom command-line options.
fn interactive_agents(dir: &Path) -> String {
    let mut script = String::new();
    for (name, option) in [("claude", "--resume"), ("codex", "resume")] {
        let Ok(argv) = texo_cli::prepare_tui_hooks(
            &[name.to_owned()], &dir.join("agents"), dir, &mut Vec::new(),
        ) else { continue };
        let prefix = argv.iter().map(|arg| sh_quote(arg)).collect::<Vec<_>>().join(" ");
        script.push_str(&format!(r#"
if command -v {name} >/dev/null 2>&1 && ! alias {name} >/dev/null 2>&1 && ! typeset -f {name} >/dev/null 2>&1; then
    function {name} {{
        if [[ $# == 0 || ( $# == 2 && ${{1-}} == {option} ) ]]; then
            command {prefix} "$@"
        else
            command {name} "$@"
        fi
    }}
fi
"#));
    }
    script
}

#[cfg(test)]
mod tests {
    use super::*;
    fn temporary() -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "texo-shell-hooks-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }
    #[tokio::test]
    async fn zsh_sources_only_the_effective_home_and_records_original_pipeline() {
        use std::process::Stdio;
        use std::time::Duration;
        use tokio::io::AsyncWriteExt;

        if !Path::new("/bin/zsh").exists() {
            return;
        }
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().join("home");
        std::fs::create_dir(&home).unwrap();
        std::fs::write(home.join(".zshrc"), "printf USER_CONFIG_LOADED\n").unwrap();
        let mut argv = vec!["/bin/zsh".into(), "-l".into(), "-i".into()];
        let mut env = vec![("HOME".into(), home.to_str().unwrap().into())];
        prepare_at(&dir.path().join("hooks"), &mut argv, &mut env).unwrap();
        let mut command = tokio::process::Command::new(&argv[0]);
        command
            .args(&argv[1..])
            .envs(env)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        // Interactive zsh can open /dev/tty even with piped stdin. Give the test
        // its own session so it always reads the script and leaves the build terminal alone.
        unsafe {
            // SAFETY: setsid is async-signal-safe between fork and exec.
            command.pre_exec(|| rustix::process::setsid().map(|_| ()).map_err(Into::into));
        }
        let mut child = command.spawn().unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(b"printf '%s\\n' 'a;b' | cat\nexit\n")
            .await
            .unwrap();
        let output = tokio::time::timeout(Duration::from_secs(10), child.wait_with_output())
            .await
            .expect("interactive zsh did not finish the piped script within 10 seconds")
            .unwrap();
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        let text = String::from_utf8_lossy(&output.stdout);
        assert!(text.contains("USER_CONFIG_LOADED"), "{text}");
        assert!(
            text.contains("7502;printf '%s\\\\n' 'a\\x3bb' | cat;"),
            "{text}"
        );
    }
    #[test]
    fn bash_preserves_login_argv_and_uses_one_time_prompt_bootstrap() {
        let dir = temporary();
        let mut argv = vec!["/bin/bash".into(), "-l".into(), "-i".into()];
        let original = argv.clone();
        let mut env = vec![("PROMPT_COMMAND".into(), "printf CUSTOM_PROMPT".into())];
        prepare_at(&dir, &mut argv, &mut env).unwrap();
        assert_eq!(argv, original);
        let (_, prompt) = env.last().unwrap();
        assert!(prompt.ends_with("; printf CUSTOM_PROMPT"));
        assert!(dir.join("bash-bootstrap").exists());
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn noninteractive_commands_and_other_programs_are_untouched() {
        let dir = temporary();
        for mut argv in [
            vec!["bash".into(), "-c".into(), "echo hi".into()],
            vec!["claude".into()],
        ] {
            let original = argv.clone();
            let mut env = vec![];
            prepare_at(&dir.join("unused"), &mut argv, &mut env).unwrap();
            assert_eq!(argv, original);
            assert!(env.is_empty());
            assert!(!dir.join("unused").exists());
        }
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn bash_records_current_whole_input_and_omits_ignored_history() {
        let bash = ["/opt/homebrew/bin/bash", "/usr/bin/bash", "/bin/bash"]
            .into_iter()
            .find(|p| Path::new(p).exists())
            .unwrap();
        let version = std::process::Command::new(bash)
            .args(["-c", "echo $BASH_VERSION"])
            .output()
            .unwrap();
        if String::from_utf8_lossy(&version.stdout).starts_with("3.") {
            return;
        }
        let dir = temporary();
        let mut argv = vec![bash.into(), "-i".into()];
        let mut env = vec![
            ("HOME".into(), dir.to_str().unwrap().into()),
            ("HISTFILE".into(), "/dev/null".into()),
        ];
        prepare_at(&dir.join("hooks"), &mut argv, &mut env).unwrap();
        use std::io::{Read, Write};
        let pair = portable_pty::native_pty_system().openpty(portable_pty::PtySize { rows:24, cols:80, pixel_width:0,pixel_height:0 }).unwrap();
        let mut command = portable_pty::CommandBuilder::new(&argv[0]); command.args(&argv[1..]);
        for (key, value) in env { command.env(key, value); }
        let mut child = pair.slave.spawn_command(command).unwrap(); drop(pair.slave);
        let mut reader = pair.master.try_clone_reader().unwrap();
        let output = std::thread::spawn(move || { let mut bytes = Vec::new(); let _ = reader.read_to_end(&mut bytes); bytes });
        let mut writer = pair.master.take_writer().unwrap();
        writer.write_all(b"HISTCONTROL=ignorespace\nprintf '%s\\n' 'a;b' | cat\n echo hidden_command\nexit\n").unwrap();
        child.wait().unwrap(); drop(writer); drop(pair.master);
        let bytes = output.join().unwrap();
        let text = String::from_utf8_lossy(&bytes);
        assert!(
            text.contains("7502;printf '%s\\\\n' 'a\\x3bb' | cat;"),
            "{text}"
        );
        assert!(
            !text.contains("7502; echo hidden_command"),
            "ignored history must not be recorded: {text}"
        );
        std::fs::remove_dir_all(dir).unwrap();
    }
}
