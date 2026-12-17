//! Bounded, read-only recovery facts. Never execute a repair or grant permission.
use crate::protocol::Call;
use serde_json::{Value, json};
use std::path::{Component, Path};

pub fn missing_preview(root: &Path) -> Option<Value> {
    if [".texo/launch.json", ".claude/launch.json"].iter().any(|path|
        !matches!(root.join(path).symlink_metadata(), Err(e) if e.kind() == std::io::ErrorKind::NotFound)) {
        return None;
    }
    Some(
        json!({"configuration_path":".texo/launch.json","parent_directory":".texo",
        "template":{"version":"0.0.1","configurations":[{"name":"preview",
            "runtimeExecutable":"<project executable>","runtimeArgs":["<project entry point>"],"port":4173}]},
        "next_steps":"Select the executable, arguments and port from this project's actual start command. Create the parent directory and configuration, then call configurations and start with its returned config_sha256. The template is not a runnable command or authorization.",
        "performed_changes":false}),
    )
}

pub fn hint(root: &Path, call: &Call, result: &Value) -> Option<Value> {
    if call.name != "write_file"
        || result["error"]
            .as_str()
            .is_some_and(|e| e.to_lowercase().contains("denied"))
    {
        return None;
    }
    let requested = Path::new(call.arguments["path"].as_str()?);
    let relative = if requested.is_absolute() {
        requested.strip_prefix(root).ok()?
    } else {
        requested
    };
    let parent = relative.parent()?;
    let mut current = root.to_path_buf();
    for component in parent.components() {
        match component {
            Component::CurDir => continue,
            Component::Normal(name) => current.push(name),
            _ => return None,
        }
        match current.symlink_metadata() {
            Ok(metadata) if metadata.file_type().is_symlink() || !metadata.is_dir() => return None,
            Ok(_) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return None,
        }
    }
    if current.exists() {
        return None;
    }
    Some(
        json!({"cause":"parent_directory_missing","parent_directory":parent,
        "next_steps":"Create this workspace directory through an authorized shell command, then retry the same write_file. No file or directory has been created by this hint.",
        "performed_changes":false}),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn recovery_hints_do_not_create_paths_or_follow_unsafe_parents() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        let mut call = Call {
            id: "write".into(),
            name: "write_file".into(),
            arguments: json!({"path":"src/deep/file.rs"}),
        };
        let failure = json!({"ok":false,"error":"No such file or directory"});
        assert_eq!(
            hint(root, &call, &failure).unwrap()["parent_directory"],
            "src/deep"
        );
        assert!(!root.join("src").exists());
        assert!(hint(root, &call, &json!({"error":"User denied this action"})).is_none());
        call.arguments["path"] = "../outside/file".into();
        assert!(hint(root, &call, &failure).is_none());
        std::os::unix::fs::symlink("/tmp", root.join("link")).unwrap();
        call.arguments["path"] = "link/missing/file".into();
        assert!(hint(root, &call, &failure).is_none());
        assert!(missing_preview(root).is_some());
        assert!(!root.join(".texo").exists());
    }
}
