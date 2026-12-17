//!
//!

use std::path::Path;

use anyhow::{Context, Result, bail};
use texo_proto::broker::{DirEntry, DirListing};

///
const MAX_ENTRIES: usize = 4096;

pub fn list(path: &Path) -> Result<DirListing> {
    let target = if path.as_os_str().is_empty() {
        crate::hosts::home_dir()
    } else {
        path.to_path_buf()
    };

    let target = target
        .canonicalize()
        .with_context(|| format!("Cannot open {}", target.display()))?;
    if !target.is_dir() {
        bail!("{} is not a directory", target.display());
    }

    let read =
        std::fs::read_dir(&target).with_context(|| format!("Cannot read {}", target.display()))?;

    let mut entries: Vec<DirEntry> = Vec::new();
    let mut truncated = false;
    for entry in read {
        let Ok(entry) = entry else { continue };
        let path = entry.path();
        if !path.is_dir() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().into_owned();
        if entries.len() >= MAX_ENTRIES {
            truncated = true;
            break;
        }
        entries.push(DirEntry {
            hidden: name.starts_with('.'),
            name,
            path,
        });
    }

    entries.sort_by(|a, b| {
        a.name
            .to_lowercase()
            .cmp(&b.name.to_lowercase())
            .then_with(|| a.name.cmp(&b.name))
    });

    Ok(DirListing {
        parent: target.parent().map(Path::to_path_buf),
        home: crate::hosts::home_dir(),
        path: target,
        entries,
        truncated,
    })
}

#[cfg(test)]
mod tests {
    use std::path::PathBuf;

    use super::*;

    fn tmp(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("texo-dirs-{}-{}", name, std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir.canonicalize().unwrap()
    }

    #[test]
    fn only_directories_come_back() {
        let root = tmp("only-dirs");
        std::fs::create_dir(root.join("proj")).unwrap();
        std::fs::write(root.join("notes.md"), "x").unwrap();

        let listing = list(&root).unwrap();
        assert_eq!(
            listing
                .entries
                .iter()
                .map(|e| e.name.as_str())
                .collect::<Vec<_>>(),
            ["proj"]
        );
        assert_eq!(listing.entries[0].path, root.join("proj"));
    }

    #[test]
    fn hidden_is_labelled_not_dropped() {
        let root = tmp("hidden");
        std::fs::create_dir(root.join(".config")).unwrap();
        std::fs::create_dir(root.join("src")).unwrap();

        let listing = list(&root).unwrap();
        let hidden: Vec<_> = listing
            .entries
            .iter()
            .filter(|e| e.hidden)
            .map(|e| e.name.as_str())
            .collect();
        assert_eq!(hidden, [".config"]);
        assert_eq!(listing.entries.len(), 2);
    }

    #[test]
    fn sorted_case_insensitively() {
        let root = tmp("sorted");
        for name in ["Zed", "apple", "Banana"] {
            std::fs::create_dir(root.join(name)).unwrap();
        }
        let listing = list(&root).unwrap();
        assert_eq!(
            listing
                .entries
                .iter()
                .map(|e| e.name.as_str())
                .collect::<Vec<_>>(),
            ["apple", "Banana", "Zed"]
        );
    }

    #[test]
    fn empty_path_means_home() {
        let listing = list(Path::new("")).unwrap();
        assert_eq!(
            listing.path,
            crate::hosts::home_dir().canonicalize().unwrap()
        );
    }

    #[test]
    fn a_path_that_is_not_there_says_so() {
        let root = tmp("missing");
        let err = list(&root.join("nope")).unwrap_err().to_string();
        assert!(err.contains("Cannot open"), "{err}");
    }

    #[test]
    fn a_file_is_not_a_directory() {
        let root = tmp("file");
        std::fs::write(root.join("a.txt"), "x").unwrap();
        let err = list(&root.join("a.txt")).unwrap_err().to_string();
        assert!(err.contains("not a directory"), "{err}");
    }

    #[test]
    fn dot_dot_is_resolved_before_it_goes_back() {
        let root = tmp("dotdot");
        std::fs::create_dir(root.join("a")).unwrap();
        let listing = list(&root.join("a").join("..")).unwrap();
        assert_eq!(listing.path, root);
    }

    #[test]
    fn the_root_has_no_parent() {
        let listing = list(Path::new("/")).unwrap();
        assert_eq!(listing.parent, None);
    }

    #[test]
    fn a_broken_symlink_is_not_offered() {
        let root = tmp("broken-link");
        std::os::unix::fs::symlink(root.join("gone"), root.join("dangling")).unwrap();
        let listing = list(&root).unwrap();
        assert!(listing.entries.is_empty(), "{:?}", listing.entries);
    }

    #[test]
    fn a_symlink_to_a_directory_is_offered() {
        let root = tmp("good-link");
        std::fs::create_dir(root.join("real")).unwrap();
        std::os::unix::fs::symlink(root.join("real"), root.join("link")).unwrap();
        let listing = list(&root).unwrap();
        assert_eq!(
            listing
                .entries
                .iter()
                .map(|e| e.name.as_str())
                .collect::<Vec<_>>(),
            ["link", "real"]
        );
    }
}
