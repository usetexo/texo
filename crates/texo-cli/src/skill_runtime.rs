//! Local, edition-bound skill discovery. No global Agent settings or project files.
use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
};
use texo_agent_protocol::texo_skill::{DESCRIPTION, ENTRY, GUIDES, NAME};

#[derive(clap::Subcommand)]
pub enum Action {
    /// Print the overview or one bundled guide (e.g. sessions or references/sessions.md)
    Show { topic: Option<String> },
}

fn show_footer() -> String {
    if NAME == "texo" {
        "\nRead linked guides with `texo skill show <references/file.md>`.".to_string()
    } else {
        format!(
            "\nRead linked guides with `texo skill show <references/file.md>`. Outside Texo use `{NAME}` as the executable."
        )
    }
}

impl Action {
    pub fn show(&self) -> Result<()> {
        let Self::Show { topic } = self;
        print!("{}", guide(topic.as_deref())?);
        if topic.is_none() {
            println!("{}", show_footer());
        }
        Ok(())
    }
}

fn guide(topic: Option<&str>) -> Result<&'static str> {
    let Some(topic) = topic else { return Ok(ENTRY) };
    GUIDES
        .iter()
        .find_map(|&(path, contents)| {
            (topic == path || format!("references/{topic}.md") == path).then_some(contents)
        })
        .context("Unknown skill guide. Run 'texo skill show' for the list.")
}

pub fn stub() -> String {
    format!(
        "---\nname: {NAME}\ndescription: {DESCRIPTION}\n---\n\nRead the installed guide with `{NAME} skill show`. Inside Texo use the host's `texo` executable.\n"
    )
}

pub fn hint() -> String {
    "Texo host context: for Texo operations only, consult `texo skill show` and its linked guides."
        .to_string()
}

// Scan only an exact, single-edition directory. Claude accepts other plugin
// components (including hooks), so never pass the whole Resources directory.
fn exact(dir: &Path) -> bool {
    let count = |dir: &Path, n| {
        !dir.is_symlink() && fs::read_dir(dir).is_ok_and(|items| items.count() == n)
    };
    count(dir, 2)
        && count(&dir.join("references"), GUIDES.len())
        && GUIDES
            .iter()
            .copied()
            .chain([("SKILL.md", ENTRY)])
            .all(|(path, text)| {
                let file = dir.join(path);
                file.symlink_metadata()
                    .is_ok_and(|m| m.is_file() && m.len() == text.len() as u64)
                    && fs::read_to_string(file).ok().as_deref() == Some(text)
            })
}

fn bundle() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let mac = exe.parent()?;
    if mac.file_name()? != "MacOS" {
        return None;
    }
    let dir = mac.parent()?.join("Resources/skills").join(NAME);
    exact(&dir).then_some(dir)
}

// A standalone Core also contains all resources. Publish a complete, immutable
// tree in Texo's private data root, keyed by content (including channel flags).
fn materialize(base: &Path) -> Result<PathBuf> {
    use sha2::{Digest, Sha256};
    let mut hash = Sha256::new();
    for (path, body) in GUIDES.iter().copied().chain([("SKILL.md", ENTRY)]) {
        hash.update(path);
        hash.update(body);
    }
    let root = base.join(format!("{:x}", hash.finalize()));
    let dir = root.join(NAME);
    if !root.try_exists()? {
        fs::create_dir_all(base)?;
        let temp = tempfile::tempdir_in(base)?;
        let out = temp.path().join(NAME);
        fs::create_dir_all(out.join("references"))?;
        for (path, text) in GUIDES.iter().copied().chain([("SKILL.md", ENTRY)]) {
            fs::write(out.join(path), text)?;
        }
        if let Err(err) = fs::rename(temp.path(), &root) {
            if !root.is_dir() {
                return Err(err.into());
            }
        }
    }
    ensure!(
        !root.is_symlink() && exact(&dir),
        "Unexpected Texo skill cache contents"
    );
    Ok(dir)
}

#[cfg(test)]
fn runtime_root() -> PathBuf {
    thread_local! { static CACHE: tempfile::TempDir = tempfile::tempdir().unwrap(); }
    CACHE.with(|cache| cache.path().to_path_buf())
}

#[cfg(not(test))]
fn runtime_root() -> PathBuf {
    texo_proto::paths::root().join("runtime-skills")
}

pub fn directory() -> Option<PathBuf> {
    bundle().or_else(|| materialize(&runtime_root()).ok())
}

pub fn claude(argv: &mut Vec<String>) {
    if let Some(dir) = directory() {
        argv.extend(["--plugin-dir".into(), dir.display().to_string()]);
    } else {
        argv.extend(["--append-system-prompt".into(), hint()]);
    }
}

pub fn opencode(config: &mut Value, major: u32, dir: &Path) -> Result<()> {
    let object = config
        .as_object_mut()
        .context("Expected an OpenCode configuration object")?;
    let skills = object
        .entry("skills")
        .or_insert_with(|| if major >= 2 { json!([]) } else { json!({}) });
    let paths = if major >= 2 {
        skills
    } else {
        skills
            .as_object_mut()
            .context("Expected OpenCode 1 skills object")?
            .entry("paths")
            .or_insert_with(|| json!([]))
    };
    let paths = paths
        .as_array_mut()
        .context("Expected OpenCode skill paths")?;
    let path = json!(dir);
    if !paths.contains(&path) {
        paths.push(path);
    }
    Ok(())
}

// Save just the last local adapter observation for this build. Never persist
// prompt text, session identifiers, vendor configuration or child responses.
const MODES: &[(&str, &str)] = &[
    ("texo-agent", "builtin"),
    ("codex", "extraRoots"),
    ("claude", "plugin-dir"),
    ("opencode", "inline-config"),
    ("deepseek", "profile-patch"),
    ("kimi", "guide"),
    ("antigravity", "guide"),
    ("minimax", "guide"),
    ("grok", "guide"),
];

fn receipt(agent: &str) -> PathBuf {
    runtime_root().join(format!("last-{NAME}-{agent}.json"))
}

pub fn record(agent: &str, status: &str) {
    if !MODES.iter().any(|(a, _)| *a == agent) {
        return;
    }
    let file = receipt(agent);
    let Some(parent) = file.parent() else { return };
    if fs::create_dir_all(parent).is_err() {
        return;
    }
    if let Ok(mut tmp) = tempfile::NamedTempFile::new_in(parent) {
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs();
        if serde_json::to_writer(
            &mut tmp,
            &json!({"build":texo_proto::BUILD_SHA,"status":status,"time":now}),
        )
        .is_ok()
        {
            let _ = tmp.persist(file);
        }
    }
}

pub fn diagnostics(json_out: bool) -> Value {
    let mut results = json!({});
    for &(agent, mode) in MODES {
        let path = receipt(agent);
        let last = path
            .symlink_metadata()
            .ok()
            .filter(|m| m.is_file() && m.len() < 512)
            .and_then(|_| fs::read(path).ok())
            .and_then(|v| serde_json::from_slice::<Value>(&v).ok())
            .filter(|v| v["build"] == texo_proto::BUILD_SHA);
        let status =
            last.as_ref()
                .and_then(|v| v["status"].as_str())
                .unwrap_or(if agent == "texo-agent" {
                    "bundled"
                } else {
                    "unobserved"
                });
        let mode = if status.starts_with("guide_") {
            "guide"
        } else {
            mode
        };
        results[agent] = json!({"mode":mode,"last_status":status,"last_observed":last.as_ref().and_then(|v|v["time"].as_u64())});
        if !json_out {
            println!("Skill     {agent}: {mode} (last: {status})");
        }
    }
    results
}

pub fn observe_commands(agent: &str, commands: &[Value]) {
    let listed = commands.iter().any(|c| {
        c["name"]
            .as_str()
            .is_some_and(|name| name == NAME || name == format!("{NAME}:{NAME}"))
    });
    if listed {
        record(agent, "listed");
    } else if agent == "claude" {
        record(agent, "not_listed");
    }
}

// Keep the patch alive exactly as long as the child. Insert an independent
// provider: changing the default provider's config would replace user options.
pub enum AcpSkill {
    OpenCode(String),
    DeepSeek(tempfile::NamedTempFile),
    Guide,
}

impl AcpSkill {
    pub async fn prepare(agent: &str, bin: &str, cwd: &Path) -> Result<Self> {
        match agent {
            "opencode" => {
                let program = bin.to_string();
                let cwd = cwd.to_owned();
                let major = tokio::task::spawn_blocking(move || {
                    crate::tui_hooks::opencode_major(&[program], &cwd, &[])
                })
                .await??
                .context("Unknown OpenCode version")?;
                ensure!(
                    major == 1 || major == 2,
                    "Unknown OpenCode configuration format"
                );
                let dir = directory().context("No skill tree")?;
                let mut config = match std::env::var_os("OPENCODE_CONFIG_CONTENT") {
                    Some(value) => {
                        serde_json::from_str(value.to_str().context("Non UTF-8 config")?)?
                    }
                    None => json!({}),
                };
                opencode(&mut config, major, &dir)?;
                Ok(Self::OpenCode(serde_json::to_string(&config)?))
            }
            "deepseek" => {
                let real = fs::canonicalize(bin)?;
                let pkg = real
                    .parent()
                    .and_then(Path::parent)
                    .context("Unknown DSH package")?;
                ensure!(
                    pkg.join("node_modules/@deepseek-ai/dsh-skill-filesystem/package.json")
                        .is_file(),
                    "Unknown DSH skill provider"
                );
                let dir = directory().context("No skill tree")?;
                let mut patch = tempfile::Builder::new().suffix(".yml").tempfile()?;
                serde_json::to_writer(&mut patch, &deepseek_patch(&dir)?)?;
                Ok(Self::DeepSeek(patch))
            }
            _ => Ok(Self::Guide),
        }
    }

    pub fn configure(&self, command: &mut tokio::process::Command) {
        match self {
            Self::OpenCode(config) => {
                command.env("OPENCODE_CONFIG_CONTENT", config);
            }
            Self::DeepSeek(patch) => {
                command.arg("--patch").arg(patch.path());
            }
            Self::Guide => {}
        }
    }
}

fn deepseek_patch(dir: &Path) -> Result<Value> {
    let root = dir.parent().context("Missing skill parent")?;
    ensure!(
        fs::read_dir(root)?.count() == 1,
        "DSH requires a dedicated skill root"
    );
    Ok(
        json!([{"insert":[{"id":"texo-host-skills","name":"@deepseek-ai/dsh-skill-filesystem",
        "config":{"providerName":"texo-host","customSkillDirs":[root],"includeDefaultRoots":false,"watch":false}}]}]),
    )
}

pub fn add_guide(pending: &mut bool, text: &str, parts: &mut Vec<Value>) -> bool {
    let trimmed = text.trim_start();
    if !*pending || trimmed.is_empty() || trimmed.starts_with(['/', '!']) {
        return false;
    }
    *pending = false;
    parts.push(json!({"type":"text","text":hint()}));
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn diagnostics_distinguish_fallback_from_native_registration() {
        record("deepseek", "guide_sent");
        assert_eq!(diagnostics(true)["deepseek"]["mode"], "guide");
        record("deepseek", "configured");
        assert_eq!(diagnostics(true)["deepseek"]["last_status"], "configured");
        observe_commands("deepseek", &[json!({"name":NAME})]);
        assert_eq!(diagnostics(true)["deepseek"]["last_status"], "listed");
        assert_eq!(diagnostics(true)["deepseek"]["mode"], "profile-patch");
    }
    #[test]
    fn embedded_guides_only() {
        assert_eq!(guide(None).unwrap(), ENTRY);
        assert!(guide(Some("../../etc/passwd")).is_err());
        assert_eq!(
            guide(Some("sessions")).unwrap(),
            guide(Some("references/sessions.md")).unwrap()
        );
        assert!(!guide(None).unwrap().contains("texo dispatch"));
        assert!(!guide(Some("automation")).unwrap().contains("texo dispatch"));
        assert!(!guide(Some("automation")).unwrap().contains("Queued tasks"));
        let text = stub();
        assert!(text.contains(&format!("`{NAME} skill show`")));
        assert!(!text.contains("(standard edition)"));
        assert!(text.contains(if texo_agent_protocol::texo_skill::EDITION == "internal" {
            "description: Operate Texo Dev sessions,"
        } else {
            "description: Operate Texo sessions,"
        }));
        assert!(!text.contains("expect-edition"));
        assert!(!text.to_ascii_lowercase().contains("mismatch"));
        let footer = show_footer();
        assert!(footer.contains("`texo skill show <references/file.md>`"));
        assert!(!footer.contains("expect-edition"));
        assert!(!footer.to_ascii_lowercase().contains("mismatch"));
    }
    #[test]
    fn core_isolated_bundle() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let dir = materialize(tmp.path())?;
        assert!(exact(&dir));
        assert_eq!(materialize(tmp.path())?, dir);
        fs::write(dir.join("hooks.json"), "{}")?;
        assert!(materialize(tmp.path()).is_err());
        Ok(())
    }
    #[test]
    fn merge_preserves_other_skills() -> Result<()> {
        let mut config = json!({"plugins":["p"],"skills":["local"]});
        for _ in 0..2 {
            opencode(&mut config, 2, Path::new("/app/skill"))?;
        }
        assert_eq!(
            config,
            json!({"plugins":["p"],"skills":["local","/app/skill"]})
        );
        assert!(opencode(&mut config, 1, Path::new("/app/skill")).is_err());
        Ok(())
    }

    #[test]
    fn fallback_only_on_first_regular_turn() {
        let mut pending = true;
        let mut parts = vec![json!({"type":"text","text":"original"})];
        for skipped in ["", "  ", " /plan", "!ls"] {
            assert!(!add_guide(&mut pending, skipped, &mut parts));
        }
        assert!(add_guide(&mut pending, "original", &mut parts));
        assert!(!add_guide(&mut pending, "next", &mut parts));
        assert_eq!(parts.len(), 2);
        assert_eq!(parts[0]["text"], "original");
        let guide_text = parts[1]["text"].as_str().unwrap();
        assert!(guide_text.contains("`texo skill show`"));
        assert!(!guide_text.contains("expect-edition"));
        assert!(!guide_text.to_ascii_lowercase().contains("mismatch"));
    }

    #[test]
    fn patch_adds_provider_instead_of_overwriting_user_config() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let dir = materialize(tmp.path())?;
        let patch = deepseek_patch(&dir)?;
        assert!(patch[0].get("id").is_none());
        assert_eq!(
            patch[0]["insert"][0]["config"]["customSkillDirs"],
            json!([dir.parent().unwrap()])
        );
        assert_eq!(patch[0]["insert"][0]["config"]["watch"], false);
        Ok(())
    }
}
