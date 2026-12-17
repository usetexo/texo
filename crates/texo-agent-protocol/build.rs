//! Render the same guides for both Cargo workspaces and the Mac bundle.
//! The packaging step runs this on the build host even when cross-compiling.
use std::{env, fs, path::PathBuf};

const LOCAL_ONLY_FORBIDDEN: &[&str] = &[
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

fn assert_clean_common(label: &str, text: &str) {
    assert!(!text.contains("expect-edition"), "Unexpected expect-edition in {}", label);
    assert!(
        !text.to_ascii_lowercase().contains("edition mismatch"),
        "Unexpected edition mismatch in {}",
        label
    );
    assert!(!text.contains("texo dispatch"), "Unexpected texo dispatch in {}", label);
    assert!(!text.contains("Queued tasks"), "Unexpected Queued tasks in {}", label);
    assert!(
        !text.contains("(standard edition)"),
        "Unexpected (standard edition) in {}",
        label
    );
}

fn assert_clean_local(label: &str, text: &str) {
    let lower = text.to_ascii_lowercase();
    for term in LOCAL_ONLY_FORBIDDEN {
        assert!(
            !lower.contains(term),
            "Unexpected cross-machine/sync term `{}` in local-only {}",
            term,
            label
        );
    }
}

fn main() {
    let bundle = env::args_os().nth(1).map(PathBuf::from);
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let source = root.join("../../skills/texo");
    let extra = root.join("src/skill_remote.md");
    let (edition, name, title) = match env::var("TEXO_EDITION").unwrap_or_default().trim() {
        "" | "external" => ("external", "texo", "Texo"),
        "internal" => ("internal", "texo-dev", "Texo Dev"),
        value => panic!("Invalid TEXO_EDITION: {value}"),
    };
    let local = match env::var("TEXO_SYNC_COMING_SOON")
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase()
        .as_str()
    {
        "" => edition != "internal",
        "1" | "true" | "yes" | "on" => true,
        "0" | "false" | "no" | "off" => false,
        value => panic!("Invalid TEXO_SYNC_COMING_SOON: {value}"),
    };
    let out = if let Some(dir) = bundle {
        dir.join(name)
    } else {
        println!("cargo:rerun-if-env-changed=TEXO_EDITION");
        println!("cargo:rerun-if-env-changed=TEXO_SYNC_COMING_SOON");
        println!("cargo:rerun-if-changed={}", source.display());
        println!("cargo:rerun-if-changed={}", extra.display());
        println!("cargo:rustc-env=TEXO_SKILL_NAME={name}");
        println!("cargo:rustc-env=TEXO_SKILL_EDITION={edition}");
        println!("cargo:rustc-check-cfg=cfg(texo_skill_local)");
        if local {
            println!("cargo:rustc-cfg=texo_skill_local");
        }
        PathBuf::from(env::var_os("OUT_DIR").unwrap())
    };
    fs::create_dir_all(out.join("references")).unwrap();
    let mut entry = fs::read_to_string(source.join("SKILL.md")).unwrap();
    if !local {
        entry = entry
            .replace(
                "Local sessions only. Cloud sync and cross-machine execution are unavailable in this distribution.",
                "For cross-machine delegation and recovery, read [Resources](references/resources.md) before choosing a host.",
            )
            .replace("local delegation", "local and cross-machine delegation");
    }
    if name == "texo-dev" {
        entry = entry
            .replace("name: texo\n", "name: texo-dev\n")
            .replace("Operate Texo ", "Operate Texo Dev ")
            .replace("# Texo\n", &format!("# {title}\n"))
            .replace(
                "Outside Texo use `texo`",
                "Outside Texo use `texo-dev` in place of the leading `texo`",
            );
    }
    assert_clean_common("SKILL.md", &entry);
    if local {
        assert_clean_local("SKILL.md", &entry);
    }
    assert!(entry.starts_with(&format!("---\nname: {name}\n")));
    assert_eq!(entry.contains("Local sessions only."), local);
    let description = entry
        .lines()
        .find_map(|line| line.strip_prefix("description: "))
        .unwrap();
    let expected_prefix = if name == "texo-dev" {
        "Operate Texo Dev sessions,"
    } else {
        "Operate Texo sessions,"
    };
    assert!(
        description.starts_with(expected_prefix),
        "Unexpected skill description: {}",
        description
    );
    assert!(
        description.is_ascii(),
        "Skill description must be ASCII English: {}",
        description
    );
    if env::args_os().len() == 1 {
        println!("cargo:rustc-env=TEXO_SKILL_DESCRIPTION={description}");
    }
    fs::write(out.join("SKILL.md"), entry).unwrap();
    for file in fs::read_dir(source.join("references")).unwrap() {
        let path = file.unwrap().path();
        if path.extension().and_then(|x| x.to_str()) != Some("md") {
            continue;
        }
        let mut text = fs::read_to_string(&path).unwrap();
        if !local && path.ends_with("resources.md") {
            text.push_str(&fs::read_to_string(&extra).unwrap());
        }
        if name == "texo-dev" && path.ends_with("commands.md") {
            text = text.replace("Ensure `texo` is on PATH.", "Ensure `texo-dev` is on PATH.");
        }
        let label = path.display().to_string();
        assert_clean_common(&label, &text);
        if local {
            assert_clean_local(&label, &text);
        }
        fs::write(out.join("references").join(path.file_name().unwrap()), text).unwrap();
    }
}
