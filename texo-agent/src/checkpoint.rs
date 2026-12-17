use crate::{protocol::id, tools};
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

#[derive(Clone, Serialize, Deserialize)]
pub struct Change {
    pub path: PathBuf,
    before: Option<String>,
    after: String,
    permissions: u32,
}
#[derive(Clone, Serialize, Deserialize)]
pub struct Checkpoint {
    pub id: String,
    pub message_count: usize,
    pub changes: Vec<Change>,
    pub shell_used: bool,
    #[serde(default)]
    pub workspace_journal: bool,
    /// Older checkpoints also included shell, hooks, MCP and linked workers.
    #[serde(default)]
    pub file_tools_only: bool,
}
impl Checkpoint {
    pub fn new(message_count: usize) -> Self {
        Self {
            id: id("checkpoint"),
            message_count,
            changes: vec![],
            shell_used: false,
            workspace_journal: true,
            file_tools_only: true,
        }
    }
    #[cfg(test)]
    pub fn record(&mut self, root: &Path, call: &crate::protocol::Call) -> Result<()> {
        if call.name == "shell"
            || call.name.starts_with("mcp_")
            || matches!(
                call.name.as_str(),
                "task_start" | "team_start" | "task_send" | "task_reply"
            )
        {
            self.shell_used = true;
        }
        if !tools::is_edit(&call.name) {
            return Ok(());
        }
        let args = &call.arguments;
        let path = tools::resolve(
            root,
            args["path"].as_str().context("Missing path")?,
            call.name == "write_file",
        )?;
        let (before, permissions) = if path.exists() {
            if call.name == "write_file" {
                bail!("File already exists");
            }
            let meta = std::fs::metadata(&path)?;
            if !meta.is_file() || meta.len() > tools::EDIT_LIMIT {
                bail!("Checkpoint requires a regular file up to 8 MiB");
            }
            (
                Some(std::fs::read_to_string(&path)?),
                meta.permissions().mode(),
            )
        } else {
            (None, 0o644)
        };
        let after = if call.name == "replace_file" {
            let text = before.as_ref().context("Missing file")?;
            if tools::text_hash(text)
                != args["expected_sha256"]
                    .as_str()
                    .context("Missing expected_sha256")?
            {
                bail!("File changed since it was read");
            }
            args["content"]
                .as_str()
                .context("Missing content")?
                .to_owned()
        } else if call.name == "write_file" {
            args["content"]
                .as_str()
                .context("Missing content")?
                .to_owned()
        } else {
            let text = before.as_ref().context("Missing file")?;
            tools::edited_text(text, args)?
        };
        if after.len() as u64 > tools::EDIT_LIMIT {
            bail!("File exceeds 8 MiB");
        }
        self.changes.push(Change {
            path,
            before,
            after,
            permissions,
        });
        Ok(())
    }
    /// Validate EVERY file before restoring any. External changes are never overwritten.
    pub fn rewind(&self, root: &Path) -> Result<usize> {
        if self.workspace_journal {
            return crate::workspace::rewind(root, &self.id);
        }
        let mut files: BTreeMap<&Path, (Option<&str>, &str, u32)> = BTreeMap::new();
        for change in &self.changes {
            files
                .entry(&change.path)
                .and_modify(|state| state.1 = &change.after)
                .or_insert((change.before.as_deref(), &change.after, change.permissions));
        }
        let _locks = files
            .keys()
            .map(|path| {
                tools::write_lock(
                    root,
                    &crate::protocol::Call {
                        id: "rewind".into(),
                        name: "edit_file".into(),
                        arguments: serde_json::json!({"path":path}),
                    },
                )
            })
            .collect::<Result<Vec<_>>>()?;
        for (path, (_, expected, _)) in &files {
            if tools::resolve(root, path.to_str().context("Non-UTF8 path")?, false)? != *path
                || std::fs::read_to_string(path)?.as_str() != *expected
            {
                bail!(
                    "Refusing rewind: {} changed outside this checkpoint",
                    path.display()
                );
            }
        }
        for (path, (before, _, permissions)) in &files {
            if let Some(before) = before {
                let temp = path.with_file_name(id(".texo-rewind"));
                std::fs::write(&temp, before)?;
                std::fs::set_permissions(&temp, std::fs::Permissions::from_mode(*permissions))?;
                std::fs::rename(temp, path)?;
            } else {
                std::fs::remove_file(path)?;
            }
        }
        Ok(files.len())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::Call;
    use serde_json::json;
    #[test]
    fn rewind_refuses_external_edits_then_restores_original() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        std::fs::write(root.join("a"), "before").unwrap();
        let mut checkpoint = Checkpoint::new(0);
        checkpoint.workspace_journal = false;
        checkpoint
            .record(
                &root,
                &Call {
                    id: "a".into(),
                    name: "edit_file".into(),
                    arguments: json!({"path":"a","old_text":"before","new_text":"after"}),
                },
            )
            .unwrap();
        std::fs::write(root.join("a"), "external").unwrap();
        assert!(checkpoint.rewind(&root).is_err());
        assert_eq!(std::fs::read_to_string(root.join("a")).unwrap(), "external");
        std::fs::write(root.join("a"), "after").unwrap();
        assert_eq!(checkpoint.rewind(&root).unwrap(), 1);
        assert_eq!(std::fs::read_to_string(root.join("a")).unwrap(), "before");
    }
}
