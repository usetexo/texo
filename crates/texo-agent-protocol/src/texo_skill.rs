//! One offline bundle for the CLI installer and Texo Agent.
pub const NAME: &str = env!("TEXO_SKILL_NAME");
pub const EDITION: &str = env!("TEXO_SKILL_EDITION");
pub const LOCAL_ONLY: bool = cfg!(texo_skill_local);
pub const DESCRIPTION: &str = env!("TEXO_SKILL_DESCRIPTION");
pub const ENTRY: &str = include_str!(concat!(env!("OUT_DIR"), "/SKILL.md"));
pub const MARKER_FILE: &str = ".texo-managed-skill";
pub const V2_MARKER: &str = "texo-skill/v2\n";
const LITE_STANDARD: &str = "texo-skill/lite/external\n";
const LITE_DEV: &str = "texo-skill/lite/internal\n";
pub const LITE_MARKER: &str = concat!("texo-skill/lite/", env!("TEXO_SKILL_EDITION"), "\n");
const STANDARD: &str = "texo-skill/v3/external\n";
const DEV: &str = "texo-skill/v3/internal\n";
pub const MARKER_VALUE: &str = concat!("texo-skill/v3/", env!("TEXO_SKILL_EDITION"), "\n");

macro_rules! guides {
    ($($name:literal),+ $(,)?) => {
        pub const GUIDES: &[(&str, &str)] = &[$((
            concat!("references/", $name, ".md"),
            include_str!(concat!(env!("OUT_DIR"), "/references/", $name, ".md")),
        )),+];
        pub const PATHS: &[&str] = &[$(concat!("references/", $name, ".md")),+];
    };
}

guides!(
    "sessions",
    "delegation",
    "teams",
    "browser",
    "automation",
    "resources",
    "commands"
);

pub const LEGACY_MARKER: &str = "texo-skill/v1\n";

pub fn marker(dir: &std::path::Path) -> Option<&'static str> {
    let file = dir.join(MARKER_FILE);
    let meta = file.symlink_metadata().ok()?;
    if !meta.is_file() || meta.len() > 64 {
        return None;
    }
    match std::fs::read_to_string(file).ok()?.as_str() {
        LITE_STANDARD => Some(LITE_STANDARD),
        LITE_DEV => Some(LITE_DEV),
        STANDARD => Some(STANDARD),
        DEV => Some(DEV),
        V2_MARKER => Some(V2_MARKER),
        LEGACY_MARKER => Some(LEGACY_MARKER),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rendered_guides_have_no_expect_edition() {
        assert_eq!(NAME, if EDITION == "internal" { "texo-dev" } else { "texo" });
        assert!(DESCRIPTION.is_ascii());
        assert!(!DESCRIPTION.contains("(standard edition)"));
        assert!(DESCRIPTION.starts_with(if EDITION == "internal" {
            "Operate Texo Dev sessions,"
        } else {
            "Operate Texo sessions,"
        }));
        assert!(ENTRY.contains("texo doctor --json"));
        assert!(!ENTRY.contains("expect-edition"));
        assert!(!ENTRY.to_ascii_lowercase().contains("edition mismatch"));
        assert!(!ENTRY.contains("texo dispatch"));
        assert!(!ENTRY.contains("Queued tasks"));
        assert!(!ENTRY.contains("(standard edition)"));
        assert_eq!(ENTRY.contains("Local sessions only."), LOCAL_ONLY);
        let local_forbidden = [
            "second host",
            "target machine",
            "upgrading machines",
            "execution host",
            "local replica",
            "--remote",
            "--auto-router",
            "--child-remote",
            "session resources route",
        ];
        if LOCAL_ONLY {
            let lower = ENTRY.to_ascii_lowercase();
            for term in local_forbidden {
                assert!(!lower.contains(term), "unexpected `{term}` in SKILL.md");
            }
        }
        for &(path, guide) in GUIDES {
            assert!(
                !guide.contains("expect-edition"),
                "unexpected expect-edition in {path}"
            );
            assert!(
                !guide.to_ascii_lowercase().contains("edition mismatch"),
                "unexpected edition mismatch in {path}"
            );
            assert!(
                !guide.contains("texo dispatch"),
                "unexpected texo dispatch in {path}"
            );
            assert!(
                !guide.contains("Queued tasks"),
                "unexpected Queued tasks in {path}"
            );
            if LOCAL_ONLY {
                let lower = guide.to_ascii_lowercase();
                for term in local_forbidden {
                    assert!(!lower.contains(term), "unexpected `{term}` in {path}");
                }
            }
        }
    }
}
