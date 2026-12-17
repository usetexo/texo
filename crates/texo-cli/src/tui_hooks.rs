//! Process-local TUI integration. Configuration stays below the session TMPDIR;
//! no user/project settings or plugin directories are installed or rewritten.
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::path::Path;
#[cfg(test)]
use std::path::PathBuf;

pub fn prepare(
    command: &[String],
    dir: &Path,
    cwd: &Path,
    env: &mut Vec<(String, String)>,
) -> Result<Vec<String>> {
    let Some(program) = command.first() else {
        return Ok(command.to_vec());
    };
    let name = Path::new(program)
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("");
    if !matches!(name, "claude" | "codex" | "opencode") {
        return Ok(command.to_vec());
    }
    if command
        .iter()
        .skip(1)
        .any(|s| matches!(s.as_str(), "--help" | "-h" | "--version" | "-V"))
    {
        return Ok(command.to_vec());
    }
    match name {
        "claude" => claude(command, dir, cwd),
        "codex" => codex(command),
        "opencode" => opencode(command, dir, cwd, env),
        _ => unreachable!(),
    }
}

fn private_json(path: &Path, value: &Value) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
    let parent = path
        .parent()
        .context("Missing session integration directory")?;
    std::fs::create_dir_all(parent)?;
    std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700))?;
    let temporary = path.with_extension(format!("{}.tmp", std::process::id()));
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&temporary)?;
    let result = (|| {
        file.write_all(&serde_json::to_vec(value)?)?;
        std::fs::rename(&temporary, path)?;
        Ok(())
    })();
    if result.is_err() {
        let _ = std::fs::remove_file(temporary);
    }
    result
}

fn claude(command: &[String], dir: &Path, cwd: &Path) -> Result<Vec<String>> {
    let mut args = Vec::new();
    let mut settings = json!({});
    let mut index = 1;
    while index < command.len() {
        let arg = &command[index];
        if arg == "--" {
            args.extend_from_slice(&command[index..]);
            break;
        }
        let value = if arg == "--settings" {
            index += 1;
            Some(
                command
                    .get(index)
                    .context("--settings requires a value")?
                    .as_str(),
            )
        } else {
            arg.strip_prefix("--settings=")
        };
        if let Some(value) = value {
            let raw = if value.trim_start().starts_with('{') {
                value.to_owned()
            } else {
                let path = cwd.join(value);
                ensure!(
                    std::fs::metadata(&path)?.len() <= 1024 * 1024,
                    "Session settings exceed 1 MiB"
                );
                std::fs::read_to_string(path)?
            };
            settings =
                serde_json::from_str(&raw).context("Invalid explicit Claude session settings")?;
        } else {
            args.push(arg.clone());
        }
        index += 1;
    }
    ensure!(
        settings.is_object(),
        "Claude session settings must be an object"
    );
    let additions = crate::hooks::session_settings(&std::env::current_exe()?);
    let hooks = settings
        .as_object_mut()
        .unwrap()
        .entry("hooks")
        .or_insert_with(|| json!({}));
    let hooks = hooks
        .as_object_mut()
        .context("Claude session hooks must be an object")?;
    for (event, groups) in additions["hooks"].as_object().unwrap() {
        let existing = hooks.entry(event).or_insert_with(|| json!([]));
        existing
            .as_array_mut()
            .context("Claude session hook groups must be arrays")?
            .extend(groups.as_array().unwrap().iter().cloned());
    }
    let path = dir.join("claude.json");
    private_json(&path, &settings)?;
    let mut result = vec![
        command[0].clone(),
        "--settings".into(),
        path.to_string_lossy().into_owned(),
    ];
    crate::skill_runtime::claude(&mut result);
    result.extend(args);
    Ok(result)
}

fn codex(command: &[String]) -> Result<Vec<String>> {
    // These are ordinary session overrides. Codex's own hook trust review is
    // preserved; never use the invocation-wide bypass or write trusted hashes.
    let hook = crate::codex::hook_command(&std::env::current_exe()?);
    let hook = serde_json::to_string(&hook)?;
    let mut result = vec![command[0].clone()];
    for event in crate::codex::HOOK_EVENTS {
        result.push("-c".into());
        result.push(format!(
            "hooks.{event}=[{{hooks=[{{type=\"command\",command={hook},timeout={}}}]}}]",
            crate::codex::hook_timeout(event)
        ));
    }
    result.extend_from_slice(&command[1..]);
    Ok(result)
}

fn opencode(
    command: &[String],
    dir: &Path,
    cwd: &Path,
    env: &mut Vec<(String, String)>,
) -> Result<Vec<String>> {
    match opencode_major(command, cwd, env)? {
        Some(1) => opencode_version(command, dir, env, 1),
        Some(major) if major >= 2 => opencode_version(command, dir, env, 2),
        _ => Ok(command.to_vec()),
    }
}

pub(crate) fn opencode_major(command: &[String], cwd: &Path, env: &[(String,String)]) -> Result<Option<u32>> {
    use std::io::Read;
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};
    // Vendor --version is read-only and never receives a prompt. Bound startup
    // time and output; an unknown wrapper/version keeps its original launch.
    let mut child = match Command::new(&command[0])
        .arg("--version")
        .current_dir(cwd)
        .envs(env.iter().map(|(k, v)| (k, v)))
        .env_remove("TEXO_SESSION")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    {
        Ok(child) => child,
        Err(_) => return Ok(None),
    };
    let deadline = Instant::now() + Duration::from_secs(2);
    let status = loop {
        if let Some(status) = child.try_wait()? {
            break status;
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return Ok(None);
        }
        std::thread::sleep(Duration::from_millis(10));
    };
    if !status.success() {
        return Ok(None);
    }
    let mut output = String::new();
    if let Some(stdout) = child.stdout.take() {
        stdout.take(512).read_to_string(&mut output)?;
    }
    let major = output.split_whitespace().find_map(|word| {
        word.trim_start_matches('v')
            .split('.')
            .next()?
            .parse::<u32>()
            .ok()
    });
    Ok(major)
}

fn opencode_version(
    command: &[String],
    dir: &Path,
    env: &mut Vec<(String, String)>,
    major: u32,
) -> Result<Vec<String>> {
    let raw = env
        .iter()
        .rev()
        .find(|(k, _)| k == "OPENCODE_CONFIG_CONTENT")
        .map(|(_, v)| v.clone())
        .or_else(|| std::env::var("OPENCODE_CONFIG_CONTENT").ok());
    let mut config: Value = raw
        .as_deref()
        .map(serde_json::from_str)
        .transpose()?
        .unwrap_or_else(|| json!({}));
    ensure!(
        config.is_object(),
        "OPENCODE_CONFIG_CONTENT must be an object"
    );
    if let Some(path) = crate::skill_runtime::directory() {
        if crate::skill_runtime::opencode(&mut config, major, &path).is_err() {
            tracing::debug!("Preserving unsupported OpenCode skills configuration");
        }
    }
    if major == 1 {
        let path = dir.join("opencode-v1.js");
        private_json(&dir.join("manifest.json"), &json!({"scope":"session"}))?;
        let source = include_str!("opencode_plugin.js")
            .replace(
                "__TEXO_BINARY__",
                &serde_json::to_string(&std::env::current_exe()?)?,
            )
            .replace(
                "export default { id: \"texo.status\", setup() {}, server: TexoStatus };",
                "export default TexoStatus;",
            );
        std::fs::write(&path, source)?;
        let plugins = config
            .as_object_mut()
            .unwrap()
            .entry("plugin")
            .or_insert_with(|| json!([]));
        plugins
            .as_array_mut()
            .context("OpenCode session plugin must be an array")?
            .push(json!(path));
        env.push((
            "OPENCODE_CONFIG_CONTENT".into(),
            serde_json::to_string(&config)?,
        ));
        return Ok(command.to_vec());
    }
    let package = dir.join("opencode/plugins/texo-tui");
    private_json(
        &package.join("package.json"),
        &json!({"name":"texo-tui","private":true,"type":"module","exports":{".":"./server.js","./tui":"./tui.js"}}),
    )?;
    std::fs::write(
        package.join("server.js"),
        "export default {id:'texo.terminal-status',setup(){},async server(){return {}}};\n",
    )?;
    std::fs::write(
        package.join("tui.js"),
        include_str!("opencode_tui_plugin.js").replace(
            "__TEXO_BINARY__",
            &serde_json::to_string(&std::env::current_exe()?)?,
        ),
    )?;
    let plugins = config
        .as_object_mut()
        .unwrap()
        .entry("plugins")
        .or_insert_with(|| json!([]));
    plugins
        .as_array_mut()
        .context("OpenCode session plugins must be an array")?
        .push(json!(package));
    env.push((
        "OPENCODE_CONFIG_CONTENT".into(),
        serde_json::to_string(&config)?,
    ));
    Ok(command.to_vec())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn argv(args: &[&str]) -> Vec<String> {
        args.iter().map(|s| (*s).into()).collect()
    }
    #[test]
    fn claude_merges_explicit_settings_and_preserves_user_hook_and_resume_arguments() {
        let root = tempfile::tempdir().unwrap();
        let user = root.path().join("user.json");
        let original = r#"{"model":"user-model","hooks":{"Stop":[{"hooks":[{"type":"command","command":"user-stop"}]}]}}"#;
        std::fs::write(&user, original).unwrap();
        let command = argv(&[
            "claude",
            "--settings",
            "user.json",
            "--resume",
            "exact-id",
            "prompt",
        ]);
        let result = prepare(
            &command,
            &root.path().join("session"),
            root.path(),
            &mut vec![],
        )
        .unwrap();
        let settings: Value = serde_json::from_slice(&std::fs::read(&result[2]).unwrap()).unwrap();
        assert_eq!(settings["model"], "user-model");
        assert_eq!(
            settings["hooks"]["Stop"][0]["hooks"][0]["command"],
            "user-stop"
        );
        assert_eq!(settings["hooks"]["Stop"].as_array().unwrap().len(), 2);
        assert_eq!(result[3], "--plugin-dir");
        assert!(Path::new(&result[4]).join("SKILL.md").exists());
        assert_eq!(&result[5..], &["--resume", "exact-id", "prompt"]);
        assert_eq!(std::fs::read_to_string(user).unwrap(), original);
        assert!(!root.path().join(".claude").exists());
    }
    #[test]
    fn codex_injection_keeps_arguments_and_does_not_bypass_trust_or_create_config() {
        let root = tempfile::tempdir().unwrap();
        let result = prepare(
            &argv(&["codex", "resume", "thread-id"]),
            root.path(),
            root.path(),
            &mut vec![],
        )
        .unwrap();
        assert_eq!(&result[result.len() - 2..], &["resume", "thread-id"]);
        assert!(
            !result
                .iter()
                .any(|s| s.contains("bypass") || s.contains("trusted_hash"))
        );
        assert_eq!(std::fs::read_dir(root.path()).unwrap().count(), 0);
    }
    #[test]
    fn opencode_extends_inline_config_without_changing_global_or_custom_directory() {
        let root = tempfile::tempdir().unwrap();
        let mut env = vec![
            ("OPENCODE_CONFIG_DIR".into(), "/user/config".into()),
            (
                "OPENCODE_CONFIG_CONTENT".into(),
                r#"{"plugins":["user-plugin"],"model":"user-model"}"#.into(),
            ),
        ];
        opencode_version(&argv(&["opencode"]), root.path(), &mut env, 2).unwrap();
        let config: Value = serde_json::from_str(&env.last().unwrap().1).unwrap();
        assert_eq!(config["plugins"][0], "user-plugin");
        assert_eq!(config["model"], "user-model");
        assert_eq!(env[0].1, "/user/config");
        assert!(
            PathBuf::from(config["plugins"][1].as_str().unwrap())
                .join("tui.js")
                .exists()
        );
    }
}
