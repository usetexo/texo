//!
//!

use sha2::{Digest, Sha256};
use std::path::Path;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-env-changed=TEXO_EDITION");
    println!("cargo::rustc-check-cfg=cfg(texo_internal)");
    let internal = match std::env::var("TEXO_EDITION").unwrap_or_default().trim() {
        "" | "external" => false,
        "internal" => {
            println!("cargo:rustc-cfg=texo_internal");
            true
        }
        value => panic!("Invalid TEXO_EDITION: {value}"),
    };

    // Host exclusion fingerprints are generated and enforced only in internal builds.
    const EXCLUDED: [&str; 2] = ["build-host", "build-host-alt"];
    let out = std::env::var_os("OUT_DIR").unwrap();
    let excluded_path = Path::new(&out).join("excluded-hosts.bin");
    let label = if internal {
        let hashes = EXCLUDED.map(|name| Sha256::digest(name).to_vec());
        std::fs::write(&excluded_path, hashes.concat()).unwrap();
        EXCLUDED[0]
    } else {
        let _ = std::fs::remove_file(&excluded_path);
        "This host"
    };
    println!("cargo:rustc-env=TEXO_EXCLUDED_HOST_LABEL={label}");

    println!("cargo:rerun-if-env-changed=TEXO_BUILD_SHA");

    let sha = std::env::var("TEXO_BUILD_SHA")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .or_else(git_short_head)
        .unwrap_or_else(|| "unknown".to_string());

    println!("cargo:rustc-env=TEXO_BUILD_SHA={sha}");
    println!("cargo:rerun-if-env-changed=TEXO_BUILD_VERSION_CODE");
    let code = std::env::var("TEXO_BUILD_VERSION_CODE")
        .ok()
        .or_else(|| {
            let root = Path::new(env!("CARGO_MANIFEST_DIR")).ancestors().nth(2)?;
            if !root.join(".git").exists() { return None; }
            let out = Command::new("git")
                .arg("-C")
                .arg(root)
                .args(["show", "-s", "--format=%ct", "HEAD"])
                .output()
                .ok()?;
            out.status
                .success()
                .then(|| String::from_utf8_lossy(&out.stdout).trim().to_string())
        })
        .and_then(|x| x.parse::<u64>().ok())
        .unwrap_or(0);
    println!("cargo:rustc-env=TEXO_BUILD_VERSION_CODE={code}");
    println!("cargo:rerun-if-env-changed=TEXO_DEFAULT_HOME_NAME");
    if let Ok(home_name) = std::env::var("TEXO_DEFAULT_HOME_NAME") {
        let trimmed = home_name.trim();
        if !trimmed.is_empty() {
            println!("cargo:rustc-env=TEXO_DEFAULT_HOME_NAME={trimmed}");
        }
    }
}

///
fn git_short_head() -> Option<String> {
    let manifest = std::env::var("CARGO_MANIFEST_DIR").ok()?;
    let root = Path::new(&manifest).ancestors().nth(2)?.to_path_buf();

    if !root.join(".git").exists() { return None; }
    let head = root.join(".git/HEAD");
    if head.exists() {
        println!("cargo:rerun-if-changed={}", head.display());
    }

    let out = Command::new("git")
        .arg("-C")
        .arg(&root)
        .args(["rev-parse", "--short", "HEAD"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let sha = String::from_utf8(out.stdout).ok()?.trim().to_string();
    (!sha.is_empty()).then_some(sha)
}
