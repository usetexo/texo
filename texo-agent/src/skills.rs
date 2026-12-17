use crate::protocol::Message;
use texo_agent_protocol::texo_skill;
use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

#[derive(Clone)]
pub struct Skill {
    pub name: String,
    description: String,
    path: PathBuf,
    manual: bool,
    required_tools: Vec<String>,
}
#[derive(Deserialize)]
struct Metadata {
    name: String,
    description: String,
    #[serde(default, rename = "disable-model-invocation")]
    manual: bool,
    // Explicit dependencies, NOT Claude's allowed-tools permission allowlist.
    #[serde(default, rename = "required-tools")]
    required_tools: Vec<String>,
}
#[derive(Clone, Default)]
pub struct Skills(pub BTreeMap<String, Skill>, Vec<String>);
struct BuiltinSkill {
    name: &'static str,
    description: &'static str,
    manual: bool,
    instructions: &'static str,
}
const BUILTINS: &[BuiltinSkill] = &[
    BuiltinSkill {
        name: "texo",
        description: texo_skill::DESCRIPTION,
        manual: false,
        instructions: texo_skill::ENTRY,
    },
    BuiltinSkill {
        name: "implementation-methods",
        description: "For substantial implementation: independent standards, integration paths, reference fidelity, evidence and delivery. Read only the relevant resource; simple directly observed fixes need no workflow or ledger.",
        manual: false,
        instructions: "Choose a relevant resource with read_skill_resource: implementation.md for integrated work, browser and reference fidelity; acceptance.md for scoped expectations and evidence. Discover verification tools with load_tools when durable notes are useful. These methods grant no permissions or automatic completion gate.",
    },
    BuiltinSkill {
        name: "review-methods",
        description: "For requested code review: trace changed contracts, producers, consumers, policies and counterexamples; distinguish introduced defects from unsupported hypotheses. Methods only; no authorization to edit or publish.",
        manual: false,
        instructions: include_str!("code_review.txt"),
    },
    BuiltinSkill {
        name: "creative-methods",
        description: "For creative artifacts: plan, inspect and improve visual, motion, audio and narrative quality against the user's actual goal and independent references.",
        manual: false,
        instructions: include_str!("creative_quality.txt"),
    },
    BuiltinSkill {
        name: "verify",
        description: "Build and exercise the actual application to verify the requested change.",
        manual: true,
        instructions: include_str!("builtin_verify.md"),
    },
    BuiltinSkill {
        name: "run",
        description: "Launch and operate the application using its project recipe.",
        manual: true,
        instructions: include_str!("builtin_run.md"),
    },
    BuiltinSkill {
        name: "run-skill-generator",
        description: "Record a successfully tested project build and launch recipe.",
        manual: true,
        instructions: include_str!("builtin_run_recipe.md"),
    },
    BuiltinSkill {
        name: "verification-methods",
        description: "Establish correct, observable standards yourself for substantial tasks, using requirements and independent references; check omitted qualities and false-positive assertions, compare stateful/visual/performance behavior, and retain unresolved differences. Load only the relevant resource. No automatic completion gate or independent review.",
        manual: false,
        instructions: include_str!("verification_methods/SKILL.md"),
    },
    BuiltinSkill {
        name: "monitoring",
        description: "Monitor a user-requested ongoing operation or release with scheduled activity wakes, role-specific probes, bounded raw samples and explicit unknown/failed health states. Status questions preserve monitoring; this does not authorize deployments or traffic changes.",
        manual: false,
        instructions: include_str!("monitoring/SKILL.md"),
    },
    BuiltinSkill {
        name: "debug",
        description: "Reproduce a reported failure, investigate errors or unexpected runtime behavior, distinguish causes using logs and focused observations, and verify the fix. Use for troubleshooting a concrete problem; ordinary successful implementation does not require this workflow.",
        manual: false,
        instructions: include_str!("builtin_debug.md"),
    },
    BuiltinSkill {
        name: "code-review",
        description: "Review a specified code change for actionable correctness defects and requirement or test coverage gaps.",
        manual: true,
        instructions: include_str!("builtin_code_review.md"),
    },
    BuiltinSkill {
        name: "simplify",
        description: "Make focused behavior-preserving improvements to code reuse, complexity and efficiency.",
        manual: true,
        instructions: include_str!("builtin_simplify.md"),
    },
    BuiltinSkill {
        name: "doctor",
        description: "Diagnose texo-agent configuration, model connections, dependencies and tool or browser availability.",
        manual: true,
        instructions: include_str!("builtin_doctor.md"),
    },
    BuiltinSkill {
        name: "skill-creator",
        description: "Create or update a reusable texo-agent skill with scoped metadata, instructions and supporting resources.",
        manual: true,
        instructions: include_str!("builtin_skill_creator.md"),
    },
    BuiltinSkill {
        name: "batch",
        description: "Decompose explicitly requested large-scale work into independent tasks, coordinate workers and verify the integrated result.",
        manual: true,
        instructions: include_str!("builtin_batch.md"),
    },
];
fn builtin_resource(name: &str, path: &str) -> Option<&'static str> {
    match (name, path) {
        ("texo", path) => texo_skill::GUIDES.iter().find(|(p, _)| *p == path).map(|(_, text)| *text),
        ("implementation-methods", "implementation.md") => Some(include_str!("implementation_quality.txt")),
        ("implementation-methods", "acceptance.md") => Some(include_str!("acceptance_quality.txt")),
        ("code-review", "contracts.md") => Some(include_str!("code_review.txt")),
        ("verification-methods", "checks.md") => {
            Some(include_str!("verification_methods/checks.md"))
        }
        ("verification-methods", "processes.md") => {
            Some(include_str!("verification_methods/processes.md"))
        }
        ("verification-methods", "evidence.md") => {
            Some(include_str!("verification_methods/evidence.md"))
        }
        ("monitoring", "collector.py") => Some(include_str!("monitoring/collector.py")),
        ("monitoring", "config.md") => Some(include_str!("monitoring/config.md")),
        _ => None,
    }
}
fn builtin(name: &str) -> Option<&'static BuiltinSkill> {
    BUILTINS.iter().find(|skill| skill.name == name)
}
impl Skills {
    #[cfg(test)]
    pub fn discover(root: &Path, extra: &[PathBuf]) -> Result<Self> {
        Self::discover_with_home(
            root,
            extra,
            std::env::var_os("HOME").as_deref().map(Path::new),
            true,
        )
    }
    pub fn discover_configured(root: &Path, extra: &[PathBuf], compatible: bool) -> Result<Self> {
        Self::discover_with_home(
            root,
            extra,
            std::env::var_os("HOME").as_deref().map(Path::new),
            compatible,
        )
    }
    fn discover_with_home(
        root: &Path,
        extra: &[PathBuf],
        home: Option<&Path>,
        compatible: bool,
    ) -> Result<Self> {
        // Later scopes override earlier names: shared < native < project < explicit.
        let mut dirs = vec![];
        if let Some(home) = home {
            if compatible {
                for dir in [".codex/skills", ".claude/skills", ".agents/skills"] {
                    dirs.push((home.join(dir), false));
                }
            }
            dirs.push((home.join(".config/texo-agent/skills"), true));
        }
        if compatible {
            for dir in [".codex/skills", ".claude/skills"] {
                dirs.push((root.join(dir), false));
            }
        }
        dirs.push((root.join(".agents/skills"), true));
        dirs.push((root.join(".texo/skills"), true));
        dirs.extend(extra.iter().cloned().map(|p| (p, true)));
        let mut result = Self::default();
        let mut insertion_order = std::collections::VecDeque::new();
        for (dir, strict) in dirs {
            if !dir.exists() {
                continue;
            }
            let paths = skill_paths(&dir);
            let paths = match paths {
                Ok(paths) => paths,
                Err(error) if !strict => {
                    result.warn(&dir, &error);
                    continue;
                }
                Err(error) => return Err(error),
            };
            for path in paths {
                // Managed compatibility copies can lag behind this binary. Explicit,
                // project and user-authored skills retain their usual precedence.
                if !strict && (path.ends_with("texo/SKILL.md") || path.ends_with("texo-dev/SKILL.md"))
                    && path.parent().and_then(texo_skill::marker).is_some()
                {
                    continue;
                }
                let skill = match parse(&path) {
                    Ok(skill) => skill,
                    Err(error) if !strict => {
                        result.warn(&path, &error);
                        continue;
                    }
                    Err(error) => return Err(error),
                };
                if !result.0.contains_key(&skill.name) && result.0.len() >= 200 {
                    if let Some(oldest) = insertion_order.pop_front() {
                        result.0.remove(&oldest);
                    }
                    result.warn(&path, &anyhow::anyhow!("Skill limit reached (200); a lower-priority entry was omitted; configure selected skill_dirs"));
                }
                insertion_order.retain(|name| name != &skill.name);
                insertion_order.push_back(skill.name.clone());
                result.0.insert(skill.name.clone(), skill);
            }
        }
        Ok(result)
    }
    fn warn(&mut self, path: &Path, error: &anyhow::Error) {
        if self.1.len() < 12 {
            self.1.push(format!("{}: {error}", path.display()));
        }
    }
    #[cfg(test)]
    pub fn catalog(&self) -> Message {
        self.catalog_for(&[])
    }
    pub fn catalog_for(&self, tools: &[String]) -> Message {
        // Bound descriptions without omitting names/dependencies. Full text is available on load.
        let mut entries = Vec::new();
        let mut remaining = 32 * 1024usize;
        for skill in BUILTINS
            .iter()
            .filter(|skill| !skill.manual && !self.0.contains_key(skill.name))
        {
            entries.push(format!("{}: {}", skill.name, skill.description));
            remaining = remaining.saturating_sub(skill.description.len());
        }
        for skill in self.0.values().filter(|skill| !skill.manual) {
            let missing = skill.missing_tools(tools);
            let suffix = if missing.is_empty() {
                String::new()
            } else {
                format!(" [unavailable required tools: {}]", missing.join(", "))
            };
            let description = skill.description.replace('\n', " ");
            let budget = remaining.min(512);
            let mut short = String::new();
            for ch in description.chars() {
                if short.len() + ch.len_utf8() > budget {
                    break;
                }
                short.push(ch);
            }
            remaining = remaining.saturating_sub(short.len());
            entries.push(format!(
                "{}: {}{}{}",
                skill.name,
                short,
                if short.len() < description.len() {
                    "… (load_skill for full description)"
                } else {
                    ""
                },
                suffix
            ));
        }
        let entries = entries.join("\n");
        Message::text(
            "system",
            format!(
                "Available skills (load relevant instructions using load_skill; existence is not a request, authorization, or proof of tool availability):\n{}\n{}",
                if entries.is_empty() {
                    "No automatically invocable skills discovered."
                } else {
                    &entries
                },
                if self.1.is_empty() {
                    String::new()
                } else {
                    format!(
                        "Skipped shared skill entries (bounded diagnostics):\n{}",
                        self.1.join("\n")
                    )
                }
            ),
        )
    }
    #[cfg(test)]
    pub fn load(&self, name: &str, manual: bool) -> Result<Value> {
        self.load_for(name, manual, &[])
    }
    pub fn load_for(&self, name: &str, manual: bool, tools: &[String]) -> Result<Value> {
        if !self.0.contains_key(name)
            && let Some(skill) = builtin(name)
        {
            if skill.manual && !manual {
                bail!("This skill requires explicit user invocation");
            }
            let resources: &[&str] = match name {
                "texo" => texo_skill::PATHS,
                "verification-methods" => &["checks.md", "processes.md", "evidence.md"],
                "implementation-methods" => &["implementation.md", "acceptance.md"],
                "code-review" => &["contracts.md"],
                _ => &[],
            };
            let required: &[&str] = match name {
                "verification-methods" => &["record_check", "read_check", "set_acceptance", "reconcile_feedback"],
                "monitoring" => &["activity"],
                _ => &[],
            };
            let missing = required.iter().filter(|name| !tools.iter().any(|tool|tool.as_str()==**name)).collect::<Vec<_>>();
            return Ok(
                json!({"ok":true,"name":name,"source":"bundled","instructions":skill.instructions,
                "resources":resources,"required_tools":required,"missing_tools":missing,
                "compatibility":"Use actual session tools and project paths; this skill grants no additional permissions. Read bundled resources by name with read_skill_resource."}),
            );
        }
        let skill = self.0.get(name).context("Unknown skill")?;
        if skill.manual && !manual {
            bail!("This skill requires explicit user invocation");
        }
        Ok(
            json!({"ok":true,"name":name,"path":skill.path,"base_directory":skill.path.parent(),
            "instructions":bounded(&skill.path)?,"required_tools":skill.required_tools,
            "missing_tools":skill.missing_tools(tools),
            "compatibility":"Instructions and relative resources only. Tool names in another agent's skill are not callable unless present in this session. required-tools checks declared names only; undeclared service, executable and credential dependencies remain unverified. allowed-tools does not grant permissions. Inspect relevant dependencies; adapt to actual tools, preserve quality targets, and report concrete gaps instead of claiming unavailable actions."}),
        )
    }
    pub fn resource(&self, name: &str, requested: &str) -> Result<Value> {
        if !self.0.contains_key(name) && builtin(name).is_some() {
            let text =
                builtin_resource(name, requested).context("Unknown bundled skill resource")?;
            return Ok(
                json!({"ok":true,"name":name,"source":"bundled","path":requested,"text":text}),
            );
        }
        let skill = self.0.get(name).context("Unknown skill")?;
        let root = skill.path.parent().context("Missing skill directory")?;
        let path = root.join(requested).canonicalize()?;
        if !path.starts_with(root) {
            bail!("Resource path leaves the skill directory");
        }
        Ok(json!({"ok":true,"path":path,"text":bounded(&path)?}))
    }
    #[cfg(test)]
    pub fn expand(&self, prompt: &str) -> Result<String> {
        self.expand_for(prompt, &[])
    }
    pub fn expand_for(&self, prompt: &str, tools: &[String]) -> Result<String> {
        let Some(rest) = prompt.strip_prefix('/') else {
            return Ok(prompt.into());
        };
        // Names imported from other agents can contain spaces; match longest first.
        let name = self
            .0
            .keys()
            .map(String::as_str)
            .chain(BUILTINS.iter().map(|skill| skill.name))
            .filter(|name| {
                rest == *name
                    || rest
                        .strip_prefix(*name)
                        .is_some_and(|tail| tail.starts_with(' '))
            })
            .max_by_key(|name| name.len());
        let Some(name) = name else {
            return Ok(prompt.into());
        };
        let args = rest[name.len()..].trim_start();
        Ok(format!(
            "Explicit user invocation /{name}. Arguments: {args}\n{}",
            self.load_for(name, true, tools)?
        ))
    }
}
impl Skill {
    fn missing_tools(&self, tools: &[String]) -> Vec<String> {
        self.required_tools
            .iter()
            .filter(|name| !tools.contains(name))
            .cloned()
            .collect()
    }
}
fn skill_paths(dir: &Path) -> Result<Vec<PathBuf>> {
    let mut paths = vec![];
    for entry in std::fs::read_dir(dir)? {
        let directory = entry?.path();
        let path = directory.join("SKILL.md");
        if path.is_file() {
            paths.push(path);
        }
        // Codex's known system group; don't recursively scan caches or unrelated trees.
        if directory.file_name().is_some_and(|name| name == ".system") {
            for entry in std::fs::read_dir(directory)? {
                let path = entry?.path().join("SKILL.md");
                if path.is_file() {
                    paths.push(path);
                }
            }
        }
    }
    paths.sort();
    Ok(paths)
}
fn parse(path: &Path) -> Result<Skill> {
    let text = bounded(path)?;
    let text = text.strip_prefix('\u{feff}').unwrap_or(&text);
    let rest = text
        .strip_prefix("---\n")
        .context("SKILL.md requires YAML frontmatter")?;
    let (yaml, _) = rest
        .split_once("\n---")
        .context("Unclosed skill frontmatter")?;
    let meta: Metadata =
        serde_yaml::from_str(yaml).with_context(|| format!("Invalid skill {}", path.display()))?;
    if meta.name.trim().is_empty()
        || meta.name.len() > 128
        || meta.name.contains(['/', '\\', '\n', '\r'])
        || meta.name != meta.name.trim()
        || meta.description.trim().is_empty()
        || meta.description.len() > 4096
        || meta.required_tools.len() > 32
        || meta
            .required_tools
            .iter()
            .any(|name| name.trim().is_empty() || name.len() > 128)
    {
        bail!("Invalid skill metadata: {}", path.display());
    }
    Ok(Skill {
        name: meta.name,
        description: meta.description,
        path: path.canonicalize()?,
        manual: meta.manual,
        required_tools: meta.required_tools,
    })
}
fn bounded(path: &Path) -> Result<String> {
    if std::fs::metadata(path)?.len() > 128 * 1024 {
        bail!("Skill exceeds 128 KiB");
    }
    Ok(std::fs::read_to_string(path)?.replace("\r\n", "\n"))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn bundled_methods_are_discoverable_and_resources_are_loaded_separately() {
        let skills = Skills::default();
        let catalog = skills.catalog();
        assert!(catalog.text.contains("verification-methods:"));
        assert!(!catalog.text.contains("# Design checks from contracts"));
        let methods = skills.load("verification-methods", false).unwrap();
        assert_eq!(methods["source"], "bundled");
        assert_eq!(methods["resources"].as_array().unwrap().len(), 3);
        assert!(
            !methods["instructions"]
                .as_str()
                .unwrap()
                .contains("# Evidence and completion")
        );
        assert!(
            skills
                .resource("verification-methods", "checks.md")
                .unwrap()["text"]
                .as_str()
                .unwrap()
                .contains("independent reference")
        );
        assert!(
            skills
                .resource("verification-methods", "../checks.md")
                .is_err()
        );
        assert!(
            skills
                .resource("verification-methods", "unknown.md")
                .is_err()
        );
        assert!(skills.load("verify", false).is_err());
    }

    #[test]
    fn texo_bundle_loads_offline_and_respects_custom_overrides() {
        let root = tempfile::tempdir().unwrap();
        let home = tempfile::tempdir().unwrap();
        let discover = || Skills::discover_with_home(root.path(), &[], Some(home.path()), true).unwrap();
        let skills = discover();
        assert!(skills.catalog().text.contains("texo: "));
        let payload = skills.load("texo", false).unwrap();
        assert_eq!(payload["source"], "bundled");
        assert_eq!(payload["instructions"], texo_skill::ENTRY);
        let paths = payload["resources"].as_array().unwrap();
        assert_eq!(paths.len(), 7);
        for path in paths {
            let path = path.as_str().unwrap();
            assert!(texo_skill::ENTRY.contains(&format!("]({path})")));
            assert!(!skills.resource("texo", path).unwrap()["text"].as_str().unwrap().is_empty());
        }
        assert!(skills.resource("texo", "../SKILL.md").is_err());
        assert!(skills.expand("/texo status").unwrap().contains("Explicit user invocation /texo"));
        let dir = fixture(home.path(), ".agents/skills/texo", "texo", "", "Custom");
        assert!(discover().load("texo", false).unwrap()["instructions"].as_str().unwrap().contains("Custom"));
        std::fs::write(dir.join(texo_skill::MARKER_FILE), texo_skill::MARKER_VALUE).unwrap();
        let dev = fixture(home.path(), ".codex/skills/texo-dev", "texo-dev", "", "Different build");
        std::fs::write(dev.join(texo_skill::MARKER_FILE), "texo-skill/v3/internal\n").unwrap();
        let managed = discover();
        assert_eq!(managed.load("texo", false).unwrap()["source"], "bundled");
        assert!(managed.load("texo-dev", false).is_err());
        assert!(!managed.catalog().text.contains("texo-dev: "));
        let resources = managed.resource("texo", "references/resources.md").unwrap();
        assert_eq!(resources["text"].as_str().unwrap().contains("--auto-router"), !texo_skill::LOCAL_ONLY);
        fixture(root.path(), ".texo/skills/texo", "texo", "", "Project");
        assert!(discover().load("texo", false).unwrap()["instructions"].as_str().unwrap().contains("Project"));
    }

    #[test]
    fn project_method_override_owns_loading_resources_and_manual_visibility() {
        let root = tempfile::tempdir().unwrap();
        let directory = fixture(
            root.path(),
            ".texo/skills/methods",
            "verification-methods",
            "disable-model-invocation: true\n",
            "Project instructions",
        );
        std::fs::write(directory.join("checks.md"), "project checks").unwrap();
        let skills = Skills::discover_with_home(root.path(), &[], None, false).unwrap();
        assert!(!skills.catalog().text.contains("verification-methods:"));
        assert!(skills.load("verification-methods", false).is_err());
        assert!(
            skills.load("verification-methods", true).unwrap()["instructions"]
                .as_str()
                .unwrap()
                .contains("Project instructions")
        );
        assert_eq!(
            skills
                .resource("verification-methods", "checks.md")
                .unwrap()["text"],
            "project checks"
        );
        assert!(
            skills
                .resource("verification-methods", "evidence.md")
                .is_err()
        );
    }

    #[test]
    fn bundled_skills_require_user_invocation_and_project_recipe_overrides() {
        let mut skills = Skills::default();
        assert!(skills.load("verify", false).is_err());
        assert_eq!(skills.load("verify", true).unwrap()["source"], "bundled");
        assert!(
            skills
                .expand("/verify current change")
                .unwrap()
                .contains("actual application")
        );
        let temp = tempfile::tempdir().unwrap();
        let path = fixture(
            temp.path(),
            "verify",
            "verify",
            "",
            "Use the project-specific checks.",
        );
        let project = parse(&path.join("SKILL.md")).unwrap();
        skills.0.insert("verify".into(), project);
        let loaded = skills.load("verify", true).unwrap();
        assert!(
            loaded["instructions"]
                .as_str()
                .unwrap()
                .contains("project-specific")
        );
        assert!(loaded.get("source").is_none());
    }
    #[test]
    fn engineering_builtins_load_lazily_and_enforce_the_invocation_policy() {
        let skills = Skills::default();
        let catalog = skills.catalog().text;
        assert!(catalog.lines().any(|line| line.starts_with("debug:")));
        assert!(!catalog.contains("# Debug a concrete failure"));
        for name in [
            "debug",
            "code-review",
            "simplify",
            "doctor",
            "skill-creator",
            "batch",
        ] {
            let loaded = skills.load(name, true).unwrap();
            assert_eq!(loaded["source"], "bundled", "{name}");
            assert!(!loaded["instructions"].as_str().unwrap().trim().is_empty());
            assert_eq!(skills.load(name, false).is_ok(), name == "debug", "{name}");
            assert_eq!(
                catalog
                    .lines()
                    .any(|line| line.starts_with(&format!("{name}:"))),
                name == "debug",
                "{name}"
            );
            let expanded = skills
                .expand(&format!("/{name} src/example.rs boundary case"))
                .unwrap();
            assert!(
                expanded.starts_with(&format!(
                    "Explicit user invocation /{name}. Arguments: src/example.rs boundary case\n"
                )),
                "{name}"
            );
        }
        assert_eq!(
            skills.expand("/debugger status").unwrap(),
            "/debugger status"
        );
        assert!(skills.resource("debug", "../config.json").is_err());
    }

    #[test]
    fn project_overrides_control_new_builtin_instructions_resources_and_visibility() {
        let root = tempfile::tempdir().unwrap();
        let debug = fixture(
            root.path(),
            ".texo/skills/debug",
            "debug",
            "disable-model-invocation: true\n",
            "Project diagnosis",
        );
        std::fs::write(debug.join("notes.md"), "Project logs").unwrap();
        fixture(
            root.path(),
            ".texo/skills/code-review",
            "code-review",
            "",
            "Project review",
        );
        let skills = Skills::discover_with_home(root.path(), &[], None, false).unwrap();
        let catalog = skills.catalog().text;
        assert!(!catalog.lines().any(|line| line.starts_with("debug:")));
        assert!(catalog.lines().any(|line| line.starts_with("code-review:")));
        assert!(skills.load("debug", false).is_err());
        let loaded = skills.load("code-review", false).unwrap();
        assert!(loaded.get("source").is_none());
        assert!(
            loaded["instructions"]
                .as_str()
                .unwrap()
                .ends_with("Project review")
        );
        assert!(
            skills
                .expand("/debug failure")
                .unwrap()
                .contains("Project diagnosis")
        );
        assert_eq!(
            skills.resource("debug", "notes.md").unwrap()["text"],
            "Project logs"
        );
    }
    #[test]
    fn discovers_yaml_and_respects_manual_skills() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join(".texo/skills/test");
        std::fs::create_dir_all(&path).unwrap();
        std::fs::write(path.join("SKILL.md"), "---\nname: test\ndescription: |\n  A multiline description.\ndisable-model-invocation: true\n---\nRun tests.").unwrap();
        let skills = Skills::discover(temp.path(), &[]).unwrap();
        assert!(skills.load("test", false).is_err());
        assert!(skills.expand("/test focus").unwrap().contains("Run tests."));
        assert!(!skills.catalog().text.contains("A multiline"));
    }
    fn fixture(base: &Path, directory: &str, name: &str, extra: &str, body: &str) -> PathBuf {
        let path = base.join(directory);
        std::fs::create_dir_all(&path).unwrap();
        std::fs::write(
            path.join("SKILL.md"),
            format!("---\nname: {name}\ndescription: Fixture description\n{extra}---\n{body}"),
        )
        .unwrap();
        path
    }
    #[test]
    fn shared_system_names_and_project_precedence_are_compatible() {
        let home = tempfile::tempdir().unwrap();
        let root = tempfile::tempdir().unwrap();
        fixture(
            home.path(),
            ".codex/skills/.system/review",
            "Presentations:Review",
            "",
            "shared",
        );
        fixture(
            home.path(),
            ".agents/skills/review",
            "Presentations:Review",
            "",
            "agents",
        );
        fixture(
            root.path(),
            ".claude/skills/review",
            "Presentations:Review",
            "",
            "project",
        );
        let skills = Skills::discover_with_home(root.path(), &[], Some(home.path()), true).unwrap();
        assert!(
            skills.load("Presentations:Review", false).unwrap()["instructions"]
                .as_str()
                .unwrap()
                .ends_with("project")
        );
        fixture(
            root.path(),
            ".texo/skills/review",
            "Presentations:Review",
            "",
            "native project",
        );
        let extra = fixture(
            root.path(),
            "explicit/review",
            "Presentations:Review",
            "",
            "explicit",
        )
        .parent()
        .unwrap()
        .to_path_buf();
        let skills =
            Skills::discover_with_home(root.path(), &[extra], Some(home.path()), true).unwrap();
        assert!(
            skills.load("Presentations:Review", false).unwrap()["instructions"]
                .as_str()
                .unwrap()
                .ends_with("explicit")
        );
    }
    #[test]
    fn shared_invalid_metadata_is_reported_without_breaking_native_skills() {
        let home = tempfile::tempdir().unwrap();
        let root = tempfile::tempdir().unwrap();
        let invalid = fixture(home.path(), ".codex/skills/bad", "bad", "", "body");
        std::fs::write(invalid.join("SKILL.md"), "invalid frontmatter").unwrap();
        fixture(root.path(), ".texo/skills/good", "good", "", "works");
        let skills = Skills::discover_with_home(root.path(), &[], Some(home.path()), true).unwrap();
        assert!(skills.load("good", false).is_ok());
        assert!(skills.catalog().text.contains("Skipped shared"));
        std::fs::write(root.path().join(".texo/skills/good/SKILL.md"), "invalid").unwrap();
        assert!(Skills::discover_with_home(root.path(), &[], Some(home.path()), true).is_err());
    }
    #[test]
    fn compatibility_can_be_disabled_without_disabling_explicit_or_native_scopes() {
        let home = tempfile::tempdir().unwrap();
        let root = tempfile::tempdir().unwrap();
        fixture(home.path(), ".agents/skills/shared", "shared", "", "shared");
        fixture(root.path(), ".texo/skills/native", "native", "", "native");
        let skills =
            Skills::discover_with_home(root.path(), &[], Some(home.path()), false).unwrap();
        assert!(!skills.0.contains_key("shared"));
        assert!(skills.0.contains_key("native"));
    }
    #[test]
    fn tool_requirements_and_permission_allowlists_are_distinct() {
        let root = tempfile::tempdir().unwrap();
        fixture(
            root.path(),
            ".texo/skills/creative",
            "creative",
            "required-tools: [view_image, imagegen]\nallowed-tools: [shell]\n",
            "Create",
        );
        let skills = Skills::discover_with_home(root.path(), &[], None, true).unwrap();
        let available = vec!["view_image".to_owned()];
        let loaded = skills.load_for("creative", false, &available).unwrap();
        assert_eq!(loaded["missing_tools"], json!(["imagegen"]));
        assert!(
            skills
                .catalog_for(&available)
                .text
                .contains("unavailable required tools: imagegen")
        );
        assert_eq!(loaded["required_tools"], json!(["view_image", "imagegen"]));
    }
    #[test]
    fn relative_resources_stay_inside_the_selected_skill_and_crlf_is_normalized() {
        let root = tempfile::tempdir().unwrap();
        let path = fixture(
            root.path(),
            ".texo/skills/review",
            "Deck Review",
            "disable-model-invocation: true\n",
            "Inspect",
        );
        std::fs::write(path.join("SKILL.md"),"\u{feff}---\r\nname: Deck Review\r\ndescription: Review decks\r\ndisable-model-invocation: true\r\n---\r\nInspect").unwrap();
        std::fs::write(path.join("reference.md"), "reference").unwrap();
        std::fs::write(root.path().join("outside.md"), "outside").unwrap();
        std::os::unix::fs::symlink(root.path().join("outside.md"), path.join("escape.md")).unwrap();
        let skills = Skills::discover_with_home(root.path(), &[], None, true).unwrap();
        assert!(
            skills
                .expand("/Deck Review slides")
                .unwrap()
                .contains("Inspect")
        );
        assert!(skills.load("Deck Review", false).is_err());
        assert_eq!(
            skills.resource("Deck Review", "reference.md").unwrap()["text"],
            "reference"
        );
        assert!(skills.resource("Deck Review", "escape.md").is_err());
    }
    #[test]
    fn a_full_shared_catalog_does_not_displace_project_skills_or_expand_descriptions_unboundedly() {
        let home = tempfile::tempdir().unwrap();
        let root = tempfile::tempdir().unwrap();
        for index in 0..201 {
            fixture(
                home.path(),
                &format!(".codex/skills/s{index:03}"),
                &format!("s{index:03}"),
                "",
                "shared",
            );
        }
        fixture(root.path(), ".texo/skills/project", "project", "", "project");
        let mut skills =
            Skills::discover_with_home(root.path(), &[], Some(home.path()), true).unwrap();
        assert_eq!(skills.0.len(), 200);
        assert!(skills.0.contains_key("project"));
        for skill in skills.0.values_mut() {
            skill.description = "概念".repeat(500);
        }
        let catalog = skills.catalog();
        assert!(catalog.text.len() < 50 * 1024);
        assert!(catalog.text.contains("project:"));
        assert!(catalog.text.contains("load_skill for full description"));
    }
}
