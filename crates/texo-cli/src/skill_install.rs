//! Install, inspect, and uninstall the built-in official `texo` Agent Skill.

use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use clap::ValueEnum;
use serde::Serialize;

use texo_agent_protocol::texo_skill::{
    EDITION, ENTRY, GUIDES, LEGACY_MARKER, LITE_MARKER, LOCAL_ONLY, MARKER_FILE, MARKER_VALUE,
    NAME, V2_MARKER, marker,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, ValueEnum)]
pub enum Target {
    /// Install this edition in shared and detected Claude, Codex and Antigravity directories.
    All,
    /// Shared cross-agent standard directory (~/.agents/skills).
    Agents,
    /// Claude Code directory (~/.claude/skills).
    Claude,
    /// Codex directory (~/.codex/skills).
    Codex,
}

#[derive(Debug, Serialize)]
pub struct TargetReport {
    pub path: String,
    pub action: &'static str,
    pub installed: bool,
    pub up_to_date: bool,
}

#[derive(Debug, Serialize)]
pub struct SkillReport {
    pub skill: &'static str,
    pub edition: &'static str,
    pub local_only: bool,
    pub targets: Vec<TargetReport>,
}

pub fn run(
    target: Target,
    dir: Option<PathBuf>,
    status: bool,
    uninstall: bool,
    json_out: bool,
    lite: bool,
) -> Result<()> {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .context("Unable to determine the HOME directory")?;
    let paths = resolve_targets(&home, target, dir)?;
    let report = execute_mode(&paths, status, uninstall, lite)?;
    if json_out {
        println!("{}", serde_json::to_string_pretty(&report)?);
    } else {
        for item in &report.targets {
            let label = match item.action {
                "installed" => "Installed",
                "updated" => "Updated",
                "up_to_date" => "Up to date",
                "removed" => "Uninstalled",
                "absent" => "Not installed",
                "outdated" => "Update required",
                "unmanaged" => "User-managed",
                "other_edition" => "Different edition",
                other => other,
            };
            println!("{label}：{}", item.path);
        }
    }
    Ok(())
}

fn resolve_targets(home: &Path, target: Target, dir: Option<PathBuf>) -> Result<Vec<PathBuf>> {
    if let Some(custom) = dir {
        if custom.as_os_str().is_empty() {
            bail!("--dir must not be empty");
        }
        return Ok(vec![custom]);
    }
    let agents = home.join(".agents/skills").join(NAME);
    let claude = home.join(".claude/skills").join(NAME);
    let codex = home.join(".codex/skills").join(NAME);
    Ok(match target {
        Target::Agents => vec![agents],
        Target::Claude => vec![claude],
        Target::Codex => vec![codex],
        Target::All => {
            let mut out = vec![agents];
            if home.join(".claude").is_dir() {
                out.push(claude);
            }
            if home.join(".codex").is_dir() {
                out.push(codex);
            }
            if home.join(".gemini/antigravity").is_dir() {
                out.push(home.join(".gemini/antigravity/skills").join(NAME));
            }
            out
        }
    })
}

fn files() -> impl Iterator<Item = (&'static str, &'static str)> {
    GUIDES.iter().copied().chain([("SKILL.md", ENTRY)])
}

fn matches_file(path: &Path, expected: &str) -> bool {
    path.symlink_metadata()
        .is_ok_and(|m| m.is_file() && m.len() == expected.len() as u64)
        && fs::read_to_string(path).ok().as_deref() == Some(expected)
}

fn is_up_to_date(dir: &Path) -> bool {
    if marker(dir) == Some(LITE_MARKER) {
        return !dir.is_symlink()
            && matches_file(&dir.join("SKILL.md"), &crate::skill_runtime::stub());
    }
    marker(dir) == Some(MARKER_VALUE)
        && !dir.join("references").is_symlink()
        && files().all(|(path, content)| matches_file(&dir.join(path), content))
}

// Local diagnostics and update checks never install or refresh files.
pub(crate) fn update_available() -> Option<bool> {
    let home = PathBuf::from(std::env::var_os("HOME")?);
    let paths = resolve_targets(&home, Target::All, None).ok()?;
    managed_update(&paths)
}

fn managed_update(paths: &[PathBuf]) -> Option<bool> {
    let mut installed = false;
    for path in paths {
        if marker(path).is_some_and(belongs) {
            installed = true;
            if !is_up_to_date(path) {
                return Some(true);
            }
        }
    }
    installed.then_some(false)
}

// Previous releases shared a single unqualified directory. Only the standard
// edition may take it over. Dev always starts with its own managed copy.
fn belongs(version: &str) -> bool {
    matches!(version, MARKER_VALUE | LITE_MARKER)
        || (EDITION == "external" && matches!(version, LEGACY_MARKER | V2_MARKER))
}

fn owns(version: Option<&str>, path: &str) -> bool {
    match version {
        Some(MARKER_VALUE | V2_MARKER) => true,
        Some(LITE_MARKER) => path == "SKILL.md",
        Some(LEGACY_MARKER) => matches!(path, "SKILL.md" | "references/commands.md"),
        _ => false,
    }
}

fn preflight(dir: &Path, uninstall: bool, lite: bool) -> Result<()> {
    let version = marker(dir);
    if version.is_some_and(|m| !belongs(m)) {
        bail!("Skill belongs to a different edition: {}", dir.display());
    }
    if dir.is_symlink() || dir.join("references").is_symlink() {
        bail!(
            "Refusing to change a linked skill directory: {}",
            dir.display()
        );
    }
    if version.is_none()
        && (uninstall
            || dir.join(MARKER_FILE).is_symlink()
            || dir.join(MARKER_FILE).try_exists()?)
    {
        bail!("{} is not managed by texo install-skill", dir.display());
    }
    for (path, _) in files() {
        let file = dir.join(path);
        if (uninstall || (lite && path != "SKILL.md")) && !owns(version, path) {
            continue;
        }
        if file.is_symlink() || (file.try_exists()? && (!owns(version, path) || !file.is_file())) {
            bail!(
                "Refusing to replace unmanaged or linked file: {}",
                file.display()
            );
        }
    }
    Ok(())
}

fn write_file(path: &Path, content: &str) -> Result<()> {
    use std::io::Write;
    let mut temp =
        tempfile::NamedTempFile::new_in(path.parent().context("Missing skill directory")?)?;
    temp.write_all(content.as_bytes())?;
    temp.persist(path)
        .with_context(|| format!("Failed to install {}", path.display()))?;
    Ok(())
}

#[cfg(test)]
fn execute(paths: &[PathBuf], status: bool, uninstall: bool) -> Result<SkillReport> {
    execute_mode(paths, status, uninstall, false)
}

fn execute_mode(
    paths: &[PathBuf],
    status: bool,
    uninstall: bool,
    lite: bool,
) -> Result<SkillReport> {
    if !status {
        for dir in paths {
            if dir.try_exists()? || dir.is_symlink() {
                preflight(dir, uninstall, lite)?;
            }
        }
    }
    let mut targets = Vec::with_capacity(paths.len());
    for dir in paths {
        let installed = dir.join("SKILL.md").is_file();
        let version = marker(dir);
        let (action, installed, up_to_date) = if status {
            if is_up_to_date(dir) {
                ("up_to_date", true, true)
            } else if version.is_some_and(|m| !belongs(m)) {
                ("other_edition", installed, false)
            } else if version.is_some() {
                ("outdated", installed, false)
            } else if installed {
                ("unmanaged", true, false)
            } else {
                ("absent", false, false)
            }
        } else if uninstall {
            if version.is_none() {
                ("absent", false, false)
            } else {
                for (path, _) in files() {
                    if owns(version, path) && dir.join(path).try_exists()? {
                        fs::remove_file(dir.join(path))?;
                    }
                }
                fs::remove_file(dir.join(MARKER_FILE))?;
                // Leave directories containing other user files in place.
                let _ = fs::remove_dir(dir.join("references"));
                let _ = fs::remove_dir(dir);
                ("removed", false, false)
            }
        } else if is_up_to_date(dir) && lite == (version == Some(LITE_MARKER)) {
            ("up_to_date", true, true)
        } else {
            fs::create_dir_all(dir)?;
            if lite {
                // Remove only previously managed guides while the old ownership marker is valid.
                for &(path, _) in GUIDES {
                    if owns(version, path) && dir.join(path).try_exists()? {
                        fs::remove_file(dir.join(path))?;
                    }
                }
                write_file(&dir.join(MARKER_FILE), LITE_MARKER)?;
                write_file(&dir.join("SKILL.md"), &crate::skill_runtime::stub())?;
            } else {
                fs::create_dir_all(dir.join("references"))?;
                // Preflight has checked all new paths. Mark first so a partial write
                // can be repaired, then expose the entry point after its guides.
                write_file(&dir.join(MARKER_FILE), MARKER_VALUE)?;
                for (path, content) in files() {
                    write_file(&dir.join(path), content)?;
                }
            }
            (if installed { "updated" } else { "installed" }, true, true)
        };
        targets.push(TargetReport {
            path: dir.display().to_string(),
            action,
            installed,
            up_to_date,
        });
    }
    Ok(SkillReport {
        skill: NAME,
        edition: EDITION,
        local_only: LOCAL_ONLY,
        targets,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn embedded_examples_parse_with_real_cli() {
        use clap::{CommandFactory, Parser};
        assert!(ENTRY.starts_with(&format!("---\nname: {NAME}\n")));
        let help = crate::Cli::command().render_long_help().to_string();
        assert!(!help.contains("expect-edition"));
        assert!(ENTRY.contains("texo doctor --json"));
        assert!(!ENTRY.contains("expect-edition"));
        assert!(!ENTRY.to_ascii_lowercase().contains("edition mismatch"));
        assert!(!ENTRY.contains("texo dispatch"));
        assert!(!ENTRY.contains("Queued tasks"));
        assert!(!ENTRY.contains("(standard edition)"));
        assert_eq!(ENTRY.contains("Local sessions only."), LOCAL_ONLY);
        assert!(
            crate::Cli::try_parse_from(["texo", "--expect-edition", "external", "doctor"]).is_err()
        );
        assert!(
            crate::Cli::try_parse_from(["texo", "--expect-edition", "internal", "doctor"]).is_err()
        );
        for &(path, guide) in GUIDES {
            assert!(ENTRY.contains(&format!("]({path})")));
            assert!(!guide.contains("expect-edition"), "{path}");
            assert!(
                !guide.to_ascii_lowercase().contains("edition mismatch"),
                "{path}"
            );
            assert!(!guide.contains("texo dispatch"), "{path}");
            assert!(!guide.contains("Queued tasks"), "{path}");
            // Examples keep one command per line with single-token variables.
            let mut count = 0;
            for block in guide.split("```sh\n").skip(1) {
                for line in block.split_once("```").unwrap().0.lines() {
                    assert!(line.starts_with("texo "), "{path}: {line}");
                    assert!(!line.contains("--expect-edition"), "{path}: {line}");
                    let args = line
                        .split_ascii_whitespace()
                        .map(|s| match s.trim_matches('"') {
                            var if var.starts_with('$') && var.ends_with("REQ") => {
                                "611c5fa2-161a-4439-a444-a238ac67ca0b"
                            }
                            "$TIME" => "09:00",
                            value => value,
                        });
                    crate::Cli::try_parse_from(args)
                        .unwrap_or_else(|err| panic!("{path}: {line}\n{err}"));
                    count += 1;
                }
            }
            assert!(count > 0, "{path}");
        }
    }

    #[test]
    fn lightweight_roundtrip_keeps_personal_files() -> Result<()> {
        let home = tempfile::tempdir()?;
        let dir = home.path().join(NAME);
        let targets = std::slice::from_ref(&dir);
        execute(targets, false, false)?;
        let personal = dir.join("references/personal.md");
        fs::write(&personal, "mine")?;
        execute_mode(targets, false, false, true)?;
        assert!(is_up_to_date(&dir));
        assert!(fs::read_to_string(dir.join("SKILL.md"))?.contains("skill show"));
        assert!(!dir.join("references/commands.md").exists());
        assert_eq!(managed_update(targets), Some(false));
        execute(targets, false, false)?;
        assert!(is_up_to_date(&dir));
        execute_mode(targets, false, false, true)?;
        fs::write(dir.join("references/commands.md"), "local")?;
        assert!(execute(targets, false, false).is_err());
        execute(targets, false, true)?;
        assert_eq!(fs::read_to_string(personal)?, "mine");
        assert_eq!(
            fs::read_to_string(dir.join("references/commands.md"))?,
            "local"
        );
        Ok(())
    }

    #[test]
    fn foreign_marker_cannot_be_overwritten_or_removed() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let paths = &[dir.path().to_owned()];
        let other = if EDITION == "internal" {
            "external"
        } else {
            "internal"
        };
        fs::write(
            dir.path().join(MARKER_FILE),
            format!("texo-skill/v3/{other}\n"),
        )?;
        fs::write(dir.path().join("SKILL.md"), "foreign")?;
        assert_eq!(
            execute(paths, true, false)?.targets[0].action,
            "other_edition"
        );
        assert_eq!(managed_update(paths), None);
        assert!(execute(paths, false, false).is_err());
        assert!(execute(paths, false, true).is_err());
        assert_eq!(fs::read_to_string(dir.path().join("SKILL.md"))?, "foreign");
        Ok(())
    }

    #[test]
    fn managed_updates_detect_missing_resources_and_preserve_other_files() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let dir = tmp.path().join(NAME);
        let paths = std::slice::from_ref(&dir);
        assert_eq!(managed_update(paths), None);
        fs::create_dir_all(dir.join("references"))?;
        fs::write(dir.join(MARKER_FILE), LEGACY_MARKER)?;
        fs::write(dir.join("SKILL.md"), "old")?;
        fs::write(dir.join("references/commands.md"), "old")?;
        fs::write(dir.join("references/notes.md"), "personal")?;
        if EDITION == "internal" {
            assert_eq!(managed_update(paths), None);
            assert!(execute(paths, false, false).is_err());
            assert!(execute(paths, false, true).is_err());
            fs::write(dir.join(MARKER_FILE), MARKER_VALUE)?;
        }
        assert_eq!(managed_update(paths), Some(true));
        execute(paths, false, false)?;
        assert_eq!(managed_update(paths), Some(false));
        for (path, content) in files() {
            assert_eq!(fs::read_to_string(dir.join(path))?, content);
            fs::remove_file(dir.join(path))?;
            assert_eq!(managed_update(paths), Some(true));
            assert_eq!(execute(paths, true, false)?.targets[0].action, "outdated");
            assert!(!dir.join(path).exists());
            execute(paths, false, false)?;
        }
        execute(paths, false, true)?;
        assert_eq!(
            fs::read_to_string(dir.join("references/notes.md"))?,
            "personal"
        );
        assert!(files().all(|(p, _)| !dir.join(p).exists()));
        Ok(())
    }

    #[test]
    fn legacy_upgrade_and_uninstall_preserve_user_guides() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let dir = tmp.path().join(NAME);
        let paths = [tmp.path().join("first"), dir.clone()];
        fs::create_dir_all(dir.join("references"))?;
        fs::write(dir.join(MARKER_FILE), LEGACY_MARKER)?;
        let personal = dir.join("references/browser.md");
        fs::write(&personal, "personal")?;
        assert!(execute(&paths, false, false).is_err());
        assert!(!paths[0].exists());
        assert_eq!(execute(&paths, false, true).is_ok(), EDITION == "external");
        assert_eq!(fs::read_to_string(personal)?, "personal");
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn linked_references_cannot_redirect_install_or_removal() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let dir = tmp.path().join(NAME);
        let outside = tmp.path().join("personal");
        fs::create_dir_all(&dir)?;
        fs::create_dir_all(&outside)?;
        fs::write(dir.join(MARKER_FILE), MARKER_VALUE)?;
        fs::write(outside.join("commands.md"), "personal")?;
        std::os::unix::fs::symlink(&outside, dir.join("references"))?;
        for remove in [false, true] {
            assert!(execute(std::slice::from_ref(&dir), false, remove).is_err());
            assert_eq!(fs::read_to_string(outside.join("commands.md"))?, "personal");
        }
        Ok(())
    }

    #[test]
    fn install_status_update_and_uninstall_roundtrip() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let home = tmp.path();
        fs::create_dir_all(home.join(".claude"))?;

        assert!(
            !resolve_targets(home, Target::All, None)?
                .contains(&home.join(".gemini/antigravity/skills").join(NAME))
        );
        fs::create_dir_all(home.join(".gemini/antigravity"))?;
        let targets = resolve_targets(home, Target::All, None)?;
        assert_eq!(
            targets,
            vec![
                home.join(".agents/skills").join(NAME),
                home.join(".claude/skills").join(NAME),
                home.join(".gemini/antigravity/skills").join(NAME),
            ]
        );

        let before = execute(&targets, true, false)?;
        assert!(
            before
                .targets
                .iter()
                .all(|t| !t.installed && t.action == "absent")
        );

        let first = execute(&targets, false, false)?;
        assert!(
            first
                .targets
                .iter()
                .all(|t| t.installed && t.up_to_date && t.action == "installed")
        );

        let second = execute(&targets, false, false)?;
        assert!(second.targets.iter().all(|t| t.action == "up_to_date"));

        // Drift detection & update
        fs::write(targets[0].join("SKILL.md"), "stale")?;
        let drifted = execute(&targets, true, false)?;
        assert_eq!(drifted.targets[0].action, "outdated");
        assert!(!drifted.targets[0].up_to_date);

        let updated = execute(&targets, false, false)?;
        assert_eq!(updated.targets[0].action, "updated");
        assert_eq!(updated.targets[1].action, "up_to_date");

        // Uninstall cleanly removes only managed files
        let removed = execute(&targets, false, true)?;
        assert!(
            removed
                .targets
                .iter()
                .all(|t| !t.installed && t.action == "removed")
        );
        assert!(!targets[0].exists());
        assert!(!targets[1].exists());
        Ok(())
    }

    #[test]
    fn uninstall_refuses_unmanaged_directory() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let custom = tmp.path().join("custom-texo");
        fs::create_dir_all(&custom)?;
        fs::write(custom.join("SKILL.md"), "user authored")?;

        assert!(execute(std::slice::from_ref(&custom), false, false).is_err());
        assert_eq!(
            fs::read_to_string(custom.join("SKILL.md"))?,
            "user authored"
        );
        let err = execute(&[custom.clone()], false, true).unwrap_err();
        assert!(
            err.to_string()
                .contains("is not managed by texo install-skill")
        );
        assert!(custom.join("SKILL.md").is_file());
        Ok(())
    }
}
