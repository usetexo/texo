//! Share explicit Node version-manager selection between shell and previews.
//! No startup files, shell snippets, package downloads or global changes.
use std::{
    ffi::OsString,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};
fn executable(path: &Path) -> bool {
    std::fs::metadata(path).is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
}
fn which(path: &std::ffi::OsStr, name: &str) -> Option<PathBuf> {
    std::env::split_paths(path)
        .filter(|p| p.is_absolute())
        .map(|p| p.join(name))
        .find(|p| executable(p))
}
fn version(text: &str) -> Option<Vec<u32>> {
    let text = text.trim().strip_prefix('v').unwrap_or(text.trim());
    let parts = text
        .split('.')
        .map(str::parse)
        .collect::<Result<Vec<u32>, _>>()
        .ok()?;
    (1..=3).contains(&parts.len()).then_some(parts)
}
fn select(
    root: &Path,
    nvm: &Path,
    selected: Option<PathBuf>,
    inherited: &std::ffi::OsStr,
) -> Option<PathBuf> {
    if let Some(bin) = selected.filter(|p| p.is_absolute() && executable(&p.join("node"))) {
        return Some(bin);
    }
    let project = std::fs::read_to_string(root.join(".nvmrc")).ok();
    if project.is_none()
        && which(inherited, "node").is_some_and(|p| p.starts_with(nvm.join("versions/node")))
    {
        return None;
    }
    let wanted = project.or_else(|| std::fs::read_to_string(nvm.join("alias/default")).ok())?;
    let prefix = version(&wanted)?; // aliases containing shell syntax are never evaluated
    let mut candidates = vec![];
    for entry in std::fs::read_dir(nvm.join("versions/node"))
        .ok()?
        .take(256)
        .flatten()
    {
        let name = entry.file_name();
        let Some(v) = name.to_str().and_then(version) else {
            continue;
        };
        if v.len() == 3 && v.starts_with(&prefix) && executable(&entry.path().join("bin/node")) {
            candidates.push((v, entry.path().join("bin")));
        }
    }
    candidates.sort_by(|a, b| a.0.cmp(&b.0));
    candidates.pop().map(|(_, p)| p)
}
pub fn path(root: &Path, sandbox: &crate::config::Sandbox) -> OsString {
    let inherited = std::env::var_os("PATH").unwrap_or_else(|| "/usr/bin:/bin".into());
    let nvm = std::env::var_os("NVM_DIR")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|p| PathBuf::from(p).join(".nvm")));
    let selected = std::env::var_os("NVM_BIN").map(PathBuf::from);
    let bin = nvm.and_then(|nvm| select(root, &nvm, selected, &inherited));
    let Some(bin) = bin else {
        return inherited;
    };
    // Selecting a runtime never expands sandbox read permissions.
    if sandbox.enabled
        && !sandbox.read_paths.iter().any(|p| bin.starts_with(p))
        && !bin.starts_with(root)
    {
        return inherited;
    }
    std::env::join_paths(std::iter::once(bin).chain(std::env::split_paths(&inherited)))
        .unwrap_or(inherited)
}
pub fn guidance(root: &Path, sandbox: &crate::config::Sandbox) -> String {
    let path = path(root, sandbox);
    format!(
        "Tool execution environment: shell=/bin/sh -c; no interactive/login startup files. Resolved Node executable: {}. Shell and preview processes share this PATH selection unless a launch explicitly overrides its executable or PATH. Inspect versions once and reuse the same executable for builds, tests and preview servers; do not mix an older system Node with a newer preview Node.",
        which(&path, "node")
            .map(|p| p.display().to_string())
            .unwrap_or_else(|| "not found".into())
    )
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn honors_declared_version_without_running_aliases_or_selecting_unrelated_major() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("workspace");
        let nvm = temp.path().join("nvm");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::create_dir_all(nvm.join("alias")).unwrap();
        for version in ["v20.9.0", "v22.18.0", "v22.19.0", "v24.0.0"] {
            let bin = nvm.join("versions/node").join(version).join("bin");
            std::fs::create_dir_all(&bin).unwrap();
            std::fs::write(bin.join("node"), "fixture").unwrap();
            std::fs::set_permissions(bin.join("node"), std::fs::Permissions::from_mode(0o755))
                .unwrap();
        }
        std::fs::write(nvm.join("alias/default"), "22\n").unwrap();
        assert!(
            select(&root, &nvm, None, "/usr/bin".as_ref())
                .unwrap()
                .ends_with("v22.19.0/bin")
        );
        std::fs::write(root.join(".nvmrc"), "20.9.0").unwrap();
        assert!(
            select(&root, &nvm, None, "/usr/bin".as_ref())
                .unwrap()
                .ends_with("v20.9.0/bin")
        );
        std::fs::write(root.join(".nvmrc"), "$(touch out)").unwrap();
        assert!(select(&root, &nvm, None, "/usr/bin".as_ref()).is_none());
        assert!(!root.join("out").exists());
    }
}
