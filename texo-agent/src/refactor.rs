//! Prepare immutable WorkspaceEdit proposals; apply only after approval of that exact preview.
use crate::workspace::{self, Entry, Plan};
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};
#[derive(Serialize, Deserialize)]
struct Proposal {
    plan: Plan,
    preview: Value,
}
struct Builder<'a> {
    root: &'a Path,
    dir: PathBuf,
    plan: Plan,
}
impl Builder<'_> {
    fn path(&self, uri: &Value) -> Result<PathBuf> {
        let uri = reqwest::Url::parse(uri.as_str().context("Missing file URI")?)?;
        if uri.scheme() != "file"
            || uri
                .host_str()
                .is_some_and(|h| !h.is_empty() && h != "localhost")
            || uri.query().is_some()
            || uri.fragment().is_some()
        {
            bail!("Workspace edits require local file URIs");
        }
        let path = uri
            .to_file_path()
            .map_err(|_| anyhow::anyhow!("Invalid file URI"))?;
        // file:// URLs may use a platform alias such as /var -> /private/var.
        let mut parent = path
            .parent()
            .context("Missing file URI parent")?
            .to_path_buf();
        let mut tail = vec![
            path.file_name()
                .context("Missing file URI name")?
                .to_os_string(),
        ];
        while !parent.exists() {
            tail.push(
                parent
                    .file_name()
                    .context("Invalid file URI parent")?
                    .to_os_string(),
            );
            parent = parent.parent().context("Missing existing parent")?.into();
        }
        let mut path = parent.canonicalize()?;
        for part in tail.iter().rev() {
            path.push(part);
        }
        let relative = path
            .strip_prefix(self.root)
            .context("Refactor path is outside workspace")?
            .to_path_buf();
        workspace::safe_path(self.root, &relative)?;
        if self.dir.starts_with(self.root.join(&relative))
            || self.root.join(&relative).starts_with(&self.dir)
        {
            bail!("Refactor cannot modify its journal");
        }
        Ok(relative)
    }
    fn get(&mut self, path: &Path) -> Result<Option<Entry>> {
        if !self.plan.before.contains_key(path) {
            let value = workspace::entry(&workspace::safe_path(self.root, path)?, &self.dir, true)?;
            self.plan.before.insert(path.into(), value.clone());
            self.plan.after.insert(path.into(), value);
        }
        Ok(self.plan.after[path].clone())
    }
    fn descendants(&mut self, path: &Path) -> Result<Vec<PathBuf>> {
        let mut pending = vec![path.to_path_buf()];
        let mut result = vec![];
        while let Some(path) = pending.pop() {
            let value = self.get(&path)?;
            if value.is_none() {
                continue;
            }
            result.push(path.clone());
            if matches!(value, Some(Entry::Directory { .. })) {
                let mut children = vec![];
                if self.root.join(&path).is_dir() {
                    for entry in std::fs::read_dir(self.root.join(&path))? {
                        children.push(entry?.path().strip_prefix(self.root)?.to_path_buf());
                    }
                }
                children.extend(
                    self.plan
                        .after
                        .keys()
                        .filter(|p| p.parent() == Some(path.as_path()))
                        .cloned(),
                );
                children.sort();
                children.dedup();
                pending.extend(children);
            }
        }
        Ok(result)
    }
    fn text(&mut self, path: &Path, edits: &Value) -> Result<()> {
        let Some(Entry::File { hash, mode }) = self.get(path)? else {
            bail!("Text edit needs a regular file: {}", path.display());
        };
        if std::fs::metadata(self.dir.join("blobs").join(&hash))?.len() > 512 * 1024 {
            bail!("LSP text file exceeds 512 KiB");
        }
        let old = String::from_utf8(workspace::blob(&self.dir, &hash)?)
            .context("LSP text file is not UTF-8")?;
        if old.len() > 512 * 1024 {
            bail!("LSP text file exceeds 512 KiB");
        }
        let mut ranges = vec![];
        for edit in edits.as_array().context("Expected TextEdit array")? {
            let start = offset(&old, &edit["range"]["start"])?;
            let end = offset(&old, &edit["range"]["end"])?;
            if start > end {
                bail!("Invalid LSP range");
            }
            ranges.push((
                start,
                end,
                edit["newText"].as_str().context("Missing newText")?,
            ));
        }
        ranges.sort_by_key(|r| (r.0, r.1));
        for pair in ranges.windows(2) {
            if pair[0].1 > pair[1].0 {
                bail!("Overlapping LSP edits");
            }
        }
        let mut new = old;
        for (start, end, text) in ranges.into_iter().rev() {
            new.replace_range(start..end, text);
        }
        if new.len() > 512 * 1024 {
            bail!("LSP result exceeds 512 KiB");
        }
        self.plan.after.insert(
            path.into(),
            Some(Entry::File {
                hash: workspace::put_blob(&self.dir, new.as_bytes())?,
                mode,
            }),
        );
        Ok(())
    }
    fn resource(&mut self, edit: &Value) -> Result<()> {
        match edit["kind"].as_str() {
            Some("create") => {
                let path = self.path(&edit["uri"])?;
                let exists = self.get(&path)?.is_some();
                if exists && edit["options"]["overwrite"] != true {
                    if edit["options"]["ignoreIfExists"] == true {
                        return Ok(());
                    }
                    bail!("Create target already exists");
                }
                if matches!(self.get(&path)?, Some(Entry::Directory { .. })) {
                    bail!("Cannot overwrite a directory with create");
                }
                self.plan.after.insert(
                    path,
                    Some(Entry::File {
                        hash: workspace::put_blob(&self.dir, b"")?,
                        mode: 0o644,
                    }),
                );
            }
            Some("rename") => {
                let from = self.path(&edit["oldUri"])?;
                let to = self.path(&edit["newUri"])?;
                if from == to {
                    return Ok(());
                }
                if to.starts_with(&from) || from.starts_with(&to) {
                    bail!("Cannot rename into an ancestor/descendant");
                }
                if self.get(&to)?.is_some() {
                    if edit["options"]["overwrite"] == true {
                        for path in self.descendants(&to)? {
                            self.plan.after.insert(path, None);
                        }
                    } else if edit["options"]["ignoreIfExists"] == true {
                        return Ok(());
                    } else {
                        bail!("Rename target already exists");
                    }
                }
                if self.get(&from)?.is_none() {
                    bail!("Rename source is missing");
                }
                for path in self.descendants(&from)? {
                    let suffix = path.strip_prefix(&from)?;
                    let target = if suffix.as_os_str().is_empty() {
                        to.clone()
                    } else {
                        to.join(suffix)
                    };
                    let value = self.get(&path)?;
                    self.get(&target)?;
                    self.plan.after.insert(target, value);
                    self.plan.after.insert(path, None);
                }
            }
            Some("delete") => {
                let path = self.path(&edit["uri"])?;
                if self.get(&path)?.is_none() {
                    if edit["options"]["ignoreIfNotExists"] == true {
                        return Ok(());
                    }
                    bail!("Delete target is missing");
                }
                let paths = self.descendants(&path)?;
                if paths.len() > 1 && edit["options"]["recursive"] != true {
                    bail!("Deleting a nonempty directory requires recursive=true");
                }
                for path in paths {
                    self.plan.after.insert(path, None);
                }
            }
            _ => bail!("Unsupported WorkspaceEdit operation"),
        }
        Ok(())
    }
}
fn offset(text: &str, position: &Value) -> Result<usize> {
    let line = position["line"].as_u64().context("Invalid line")? as usize;
    let wanted = position["character"]
        .as_u64()
        .context("Invalid character")? as usize;
    let mut start = 0;
    let slice = text
        .split('\n')
        .nth(line)
        .context("Line is outside document")?;
    for part in text.split('\n').take(line) {
        start += part.len() + 1;
    }
    let slice = slice.strip_suffix('\r').unwrap_or(slice);
    let mut units = 0;
    for (byte, ch) in slice.char_indices() {
        if units == wanted {
            return Ok(start + byte);
        }
        units += ch.len_utf16();
    }
    if units == wanted {
        return Ok(start + slice.len());
    }
    bail!("UTF-16 position is outside line or splits a surrogate pair")
}
pub fn prepare(root: &Path, edit: &Value, versions: &BTreeMap<String, i64>) -> Result<Value> {
    fn annotations(value: &Value, declared: &Value) -> Result<()> {
        match value {
            Value::Object(map) => {
                if let Some(id) = map.get("annotationId")
                    && (!id.is_string() || declared.get(id.as_str().unwrap()).is_none())
                {
                    bail!("Unknown LSP change annotation");
                }
                for (key, child) in map {
                    if key != "changeAnnotations" {
                        annotations(child, declared)?;
                    }
                }
            }
            Value::Array(values) => {
                for value in values {
                    annotations(value, declared)?;
                }
            }
            _ => {}
        }
        Ok(())
    }
    annotations(edit, &edit["changeAnnotations"])?;
    let dir = workspace::journal(root)?;
    let mut builder = Builder {
        root,
        dir: dir.clone(),
        plan: Plan::default(),
    };
    if edit.is_null() {
        bail!("Language server returned no refactor");
    }
    if let Some(changes) = edit.get("documentChanges") {
        for change in changes.as_array().context("Invalid documentChanges")? {
            if change.get("kind").is_some() {
                builder.resource(change)?;
                continue;
            }
            let doc = &change["textDocument"];
            if !doc["version"].is_null() {
                let uri = doc["uri"].as_str().context("Missing document URI")?;
                let version = doc["version"]
                    .as_i64()
                    .context("Invalid document version")?;
                if versions.get(uri) != Some(&version) {
                    bail!("Refactor uses an unknown or stale document version");
                }
            }
            let path = builder.path(&doc["uri"])?;
            builder.text(&path, &change["edits"])?;
        }
    } else if let Some(changes) = edit["changes"].as_object() {
        for (uri, edits) in changes {
            let path = builder.path(&json!(uri))?;
            builder.text(&path, edits)?;
        }
    } else {
        bail!("WorkspaceEdit contains no changes");
    }
    let mut plan = builder.plan;
    let unchanged = plan
        .before
        .keys()
        .filter(|p| plan.before[*p] == plan.after[*p])
        .cloned()
        .collect::<Vec<_>>();
    for path in unchanged {
        plan.before.remove(&path);
        plan.after.remove(&path);
    }
    if plan.after.is_empty() || plan.after.len() > 256 {
        bail!("Refactor must change 1–256 paths");
    }
    // Materialize only a virtual plan. No workspace files have been changed here.
    let mut files = vec![];
    let mut rules = String::new();
    for (path, after) in &plan.after {
        let before = &plan.before[path];
        let show = |entry: &Option<Entry>| -> Result<Value> {
            Ok(match entry {
                Some(Entry::File { hash, mode }) => {
                    json!({"kind":"file","mode":mode,"sha256":hash,"text":if std::fs::metadata(dir.join("blobs").join(hash))?.len()<=512*1024 {String::from_utf8(workspace::blob(&dir,hash)?).ok()}else{None}})
                }
                other => serde_json::to_value(other)?,
            })
        };
        files.push(json!({"path":path,"before":show(before)?,"after":show(after)?}));
        let mut probe = root.join(path);
        while probe.parent().is_some_and(|p| !p.exists()) {
            probe = probe.parent().unwrap().into();
        }
        if let Some(path) = probe.to_str() {
            rules.push_str(&crate::instructions::nested(root, path)?);
        }
    }
    let proposal_id = crate::protocol::id("refactor");
    let preview = json!({"proposal_id":proposal_id,"files":files,"annotations":edit["changeAnnotations"],"instructions":rules});
    if serde_json::to_vec(&preview)?.len() > 512 * 1024 {
        bail!("Refactor preview exceeds 512 KiB; request a smaller refactor");
    }
    workspace::private_dir(&dir.join("proposals"))?;
    workspace::save(
        &dir.join("proposals").join(format!("{proposal_id}.json")),
        &Proposal {
            plan,
            preview: preview.clone(),
        },
    )?;
    Ok(preview)
}
fn load(root: &Path, args: &Value) -> Result<(PathBuf, PathBuf, Proposal)> {
    let id = args["proposal_id"]
        .as_str()
        .context("Missing proposal_id")?;
    let suffix = id
        .strip_prefix("refactor-")
        .filter(|s| s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()))
        .context("Invalid proposal_id")?;
    let dir = workspace::journal(root)?;
    let file = dir
        .join("proposals")
        .join(format!("refactor-{suffix}.json"));
    let proposal = serde_json::from_slice(
        &std::fs::read(&file).context("Proposal missing or already applied")?,
    )?;
    Ok((dir, file, proposal))
}
pub fn preview(root: &Path, args: &Value) -> Result<Value> {
    Ok(load(root, args)?.2.preview)
}
pub fn apply(root: &Path, args: &Value) -> Result<Value> {
    let (dir, file, proposal) = load(root, args)?;
    let _lock = workspace::try_lock(&dir)?;
    if dir.join("pending.json").exists() || dir.join("transaction.json").exists() {
        bail!("An incomplete workspace transaction needs inspection before applying a refactor");
    }
    if args.get("proposal") != Some(&proposal.preview) {
        bail!("Refactor preview changed since approval");
    }
    let count = workspace::apply(root, &dir, &proposal.plan)?;
    std::fs::remove_file(file)?;
    Ok(json!({"ok":true,"edits_applied":true,"paths":count,"proposal_id":args["proposal_id"]}))
}
