use std::{path::PathBuf, process::Command};

fn git(args: &[&str]) -> Option<String> {
    let output = Command::new("git").args(args).output().ok()?;
    output
        .status
        .success()
        .then(|| String::from_utf8_lossy(&output.stdout).trim().to_owned())
}
fn main() {
    println!("cargo:rerun-if-env-changed=TEXO_EDITION");
    let edition = std::env::var("TEXO_EDITION").unwrap_or_default();
    let edition = match edition.trim() {
        "" | "external" => "external",
        "internal" => "internal",
        value => panic!("Unsupported TEXO_EDITION={value:?}; expected external or internal"),
    };
    println!("cargo:rustc-env=TEXO_EDITION={edition}");
    println!("cargo:rerun-if-env-changed=TEXO_DEFAULT_HOME_NAME");
    if let Ok(home_name) = std::env::var("TEXO_DEFAULT_HOME_NAME") {
        let trimmed = home_name.trim();
        if !trimmed.is_empty() {
            println!("cargo:rustc-env=TEXO_DEFAULT_HOME_NAME={trimmed}");
        }
    }
    println!("cargo:rerun-if-env-changed=TEXO_BUILD_SHA");
    for path in [
        "src",
        "Cargo.toml",
        "Cargo.lock",
        "build.rs",
        "../crates/texo-agent-protocol",
        "../skills/texo",
    ] {
        println!("cargo:rerun-if-changed={path}");
    }
    let root = git(&["rev-parse", "--show-toplevel"]);
    for name in ["HEAD", "packed-refs"] {
        if let Some(path) = git(&["rev-parse", "--git-path", name]) {
            println!("cargo:rerun-if-changed={path}");
        }
    }
    if let Some(reference) = git(&["symbolic-ref", "-q", "HEAD"])
        && let Some(path) = git(&["rev-parse", "--git-path", &reference])
    {
        println!("cargo:rerun-if-changed={path}");
    }
    if let Some(root) = root {
        let changelog = PathBuf::from(root).join("texo-agent/CHANGELOG.md");
        if changelog.exists() {
            println!("cargo:rerun-if-changed={}", changelog.display());
        }
    }
    let sha = std::env::var("TEXO_BUILD_SHA")
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| git(&["rev-parse", "HEAD"]))
        .unwrap_or_else(|| "unknown".into());
    assert!(
        sha == "unknown"
            || (sha.len() >= 7 && sha.len() <= 64 && sha.bytes().all(|b| b.is_ascii_hexdigit())),
        "invalid TEXO_BUILD_SHA"
    );
    let dirty = git(&[
        "status",
        "--porcelain",
        "--untracked-files=normal",
        "--",
        ".",
        "../crates/texo-agent-protocol",
        "../skills/texo",
    ])
    .map(|s| (!s.is_empty()).to_string())
    .unwrap_or_else(|| "unknown".into());
    println!("cargo:rustc-env=TEXO_AGENT_BUILD_SHA={sha}");
    println!("cargo:rustc-env=TEXO_AGENT_BUILD_DIRTY={dirty}");
}
