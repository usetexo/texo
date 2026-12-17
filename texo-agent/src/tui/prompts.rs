//! Mac SavedPromptLibrary v1. TUI writers serialize read-modify-rename with a
//! sidecar lock. Swift uses atomic replacement; simultaneous cross-app commits
//! are whole-document, last-writer-wins until Swift adopts the same lock.
use super::Action;
use anyhow::{Context, Result, bail, ensure};
use serde::{Deserialize, Serialize};
use std::{collections::HashSet, fs};

#[derive(Serialize, Deserialize)]
struct Prompt {
    id: String,
    title: String,
    text: String,
}
#[derive(Serialize, Deserialize)]
struct Document {
    version: u32,
    prompts: Vec<Prompt>,
}

pub(super) fn uuid() -> String {
    let random = rand::random::<u128>() & !(0xf000u128 << 64 | 0xc000u128 << 48)
        | 0x4000u128 << 64
        | 0x8000u128 << 48;
    let s = format!("{random:032x}");
    format!(
        "{}-{}-{}-{}-{}",
        &s[..8],
        &s[8..12],
        &s[12..16],
        &s[16..20],
        &s[20..]
    )
}

pub(super) fn command(arg: &str) -> Result<Action> {
    let root = crate::edition::texo_root().context("Missing local library directory")?;
    let (verb, args) = arg.split_once(' ').unwrap_or((arg, ""));
    ensure!(
        matches!(verb, "" | "list" | "new" | "edit" | "delete" | "insert"),
        "/prompts new TITLE | TEXT · edit ID TITLE | TEXT · delete ID · insert ID"
    );
    let path = root.join("saved-prompts.json");
    let _lock = if matches!(verb, "new" | "edit" | "delete") {
        use std::os::unix::fs::OpenOptionsExt;
        fs::create_dir_all(&root)?;
        let lock = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .open(root.join("saved-prompts.lock"))?;
        lock.try_lock().context("Prompt library busy; retry")?;
        Some(lock)
    } else {
        None
    };
    let mut library: Document = match fs::read(path.as_path()) {
        Ok(bytes) => serde_json::from_slice(&bytes)?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Document {
            version: 1,
            prompts: vec![],
        },
        Err(e) => return Err(e.into()),
    };
    let mut ids = HashSet::new();
    ensure!(
        library.version == 1
            && library.prompts.iter().all(|p| {
                let id = p.id.to_ascii_lowercase();
                crate::configuration_receipts::uuid(&id)
                    && ids.insert(id)
                    && !p.title.trim().is_empty()
                    && !p.text.trim().is_empty()
            }),
        "Invalid saved-prompts.json"
    );
    let find = |id: &str| {
        library
            .prompts
            .iter()
            .position(|p| p.id.eq_ignore_ascii_case(id))
            .context("Unknown prompt ID")
    };
    match verb {
        "" | "list" => {
            let mut lines = vec!["Saved prompts · /prompts new TITLE | TEXT · edit ID TITLE | TEXT · delete ID · insert ID".to_string()];
            lines.extend(
                library
                    .prompts
                    .iter()
                    .map(|p| format!("{}  {}", p.id, p.title)),
            );
            return Ok(Action::Show(lines.join("\n")));
        }
        "insert" => return Ok(Action::Insert(library.prompts[find(args)?].text.clone())),
        "delete" => {
            let i = find(args)?;
            library.prompts.remove(i);
        }
        "new" | "edit" => {
            let (idx, body) = if verb == "edit" {
                let (id, body) = args.split_once(' ').context("Missing title and text")?;
                (Some(find(id)?), body)
            } else {
                (None, args)
            };
            let (title, text) = body.split_once('|').context("Use TITLE | TEXT")?;
            let text = text.strip_prefix(' ').unwrap_or(text);
            ensure!(!text.trim().is_empty(), "Empty prompt");
            let title = if title.trim().is_empty() {
                text.trim()
                    .lines()
                    .next()
                    .unwrap()
                    .chars()
                    .take(40)
                    .collect()
            } else {
                title.trim().to_owned()
            };
            if let Some(i) = idx {
                library.prompts[i].title = title;
                library.prompts[i].text = text.into();
            } else {
                library.prompts.insert(
                    0,
                    Prompt {
                        id: uuid(),
                        title,
                        text: text.into(),
                    },
                );
            }
        }
        _ => bail!("Unknown prompt command"),
    }
    crate::workspace::save(&path, &library)?;
    Ok(Action::Show("Saved prompts updated".into()))
}
