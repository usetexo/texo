//! Bounded workspace search. Filters narrow evidence; they never expand filesystem access.
use anyhow::{Context, Result, bail};
use globset::{Glob, GlobSet, GlobSetBuilder};
use ignore::WalkBuilder;
use regex::RegexSetBuilder;
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::BTreeSet,
    io::Read,
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
};

const FILE_LIMIT: u64 = 512 * 1024;

struct CancelOnDrop(Arc<AtomicBool>);
impl Drop for CancelOnDrop {
    fn drop(&mut self) {
        self.0.store(true, Ordering::Relaxed);
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Search {
    path: String,
    query: Option<String>,
    #[serde(default)]
    queries: Vec<String>,
    #[serde(default)]
    regex: bool,
    case_sensitive: Option<bool>,
    #[serde(default)]
    include: Vec<String>,
    #[serde(default)]
    exclude: Vec<String>,
    #[serde(default)]
    include_hidden: bool,
    #[serde(default)]
    include_ignored: bool,
    limit: Option<usize>,
}

fn globs(patterns: &[String]) -> Result<GlobSet> {
    if patterns.len() > 16 || patterns.iter().any(|p| p.is_empty() || p.len() > 1024) {
        bail!("Use at most 16 nonempty file globs, each at most 1024 bytes");
    }
    let mut builder = GlobSetBuilder::new();
    for pattern in patterns {
        builder.add(Glob::new(pattern).context("Invalid workspace-relative file glob")?);
    }
    Ok(builder.build()?)
}

pub async fn contents(root: &Path, a: Search, scan_limit: usize) -> Result<Value> {
    let limit = a.limit.unwrap_or(100);
    if !(1..=100).contains(&limit) {
        bail!("limit must be 1–100");
    }
    let queries: Vec<_> = a.query.iter().chain(a.queries.iter()).cloned().collect();
    if queries.is_empty()
        || queries.len() > 16
        || queries.iter().any(String::is_empty)
        || queries.iter().map(String::len).sum::<usize>() > 16 * 1024
    {
        bail!("Supply query and/or queries: 1–16 nonempty patterns, at most 16 KiB combined");
    }
    let patterns: Vec<_> = queries
        .iter()
        .map(|q| if a.regex { q.clone() } else { regex::escape(q) })
        .collect();
    let matcher = RegexSetBuilder::new(patterns)
        .case_insensitive(!a.case_sensitive.unwrap_or(true))
        .size_limit(2 * 1024 * 1024)
        .build()
        .context("Invalid or oversized search expression")?;
    let include = globs(&a.include)?;
    let exclude = globs(&a.exclude)?;
    let root = root.to_path_buf();
    let path = crate::tools::resolve(&root, &a.path, false)?;
    if path
        .strip_prefix(&root)?
        .components()
        .any(|c| c.as_os_str() == ".git")
    {
        bail!("Search excludes .git metadata; use an explicit read-only git query for history");
    }
    // Dropping an async spawn_blocking handle alone cannot cancel its filesystem work.
    let cancelled = Arc::new(AtomicBool::new(false));
    let _cancel_on_drop = CancelOnDrop(cancelled.clone());
    // The walker and bounded file reads are blocking filesystem work, kept off the async executor.
    tokio::task::spawn_blocking(move || -> Result<Value> {
        let excluded = Arc::new(AtomicUsize::new(0));
        let counter = excluded.clone();
        let include_ignored = a.include_ignored;
        let mut builder = WalkBuilder::new(&path);
        builder.hidden(!a.include_hidden).follow_links(false).require_git(false)
            .ignore(!a.include_ignored).git_ignore(!a.include_ignored)
            .git_exclude(!a.include_ignored).git_global(false)
            .sort_by_file_path(|a,b| a.cmp(b))
            .filter_entry(move |entry| {
                // A directly addressed directory can be inspected even when normally excluded.
                let skip = entry.depth() > 0 && (entry.file_name() == ".git"
                    || entry.file_type().is_some_and(|t| t.is_dir()) && !include_ignored
                        && matches!(entry.file_name().to_str(), Some("node_modules" | "target")));
                if skip { counter.fetch_add(1, Ordering::Relaxed); }
                !skip
            });
        let mut found = vec![];
        let (mut visited, mut searched_files) = (0, 0);
        let mut reasons = BTreeSet::new();
        let mut skipped = json!({"excluded_directories":0,"filtered_files":0,"symlinks":0,
            "oversized_files":0,"non_utf8_files":0,"binary_files":0,"unreadable_paths":0,"special_files":0});
        let increment = |counts: &mut Value, key: &str| {
            counts[key] = (counts[key].as_u64().unwrap_or(0) + 1).into();
        };
        'scan: for entry in builder.build() {
            if cancelled.load(Ordering::Relaxed) { bail!("Search cancelled"); }
            if visited == scan_limit { reasons.insert("scan_limit"); break; }
            visited += 1;
            let entry = match entry {
                Ok(entry) => entry,
                Err(_) => { increment(&mut skipped,"unreadable_paths"); continue; }
            };
            if entry.error().is_some() { increment(&mut skipped,"unreadable_paths"); }
            let file = entry.path();
            let relative = file.strip_prefix(&root)?;
            let Some(kind) = entry.file_type() else { increment(&mut skipped,"unreadable_paths"); continue; };
            if kind.is_symlink() { increment(&mut skipped,"symlinks"); continue; }
            if kind.is_dir() { continue; }
            if !kind.is_file() { increment(&mut skipped,"special_files"); continue; }
            if !include.is_empty() && !include.is_match(relative) || exclude.is_match(relative) {
                increment(&mut skipped,"filtered_files"); continue;
            }
            // O_NOFOLLOW also rejects a file swapped for a symlink after directory traversal.
            use std::os::unix::fs::OpenOptionsExt;
            let input = match std::fs::OpenOptions::new().read(true)
                .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(file) {
                Ok(input) => input,
                Err(_) => { increment(&mut skipped,"unreadable_paths"); continue; }
            };
            let metadata = match input.metadata() {
                Ok(metadata) => metadata,
                Err(_) => { increment(&mut skipped,"unreadable_paths"); continue; }
            };
            if !metadata.is_file() { increment(&mut skipped,"special_files"); continue; }
            if metadata.len() > FILE_LIMIT { increment(&mut skipped,"oversized_files"); continue; }
            let mut raw = vec![];
            if input.take(FILE_LIMIT+1).read_to_end(&mut raw).is_err() {
                increment(&mut skipped,"unreadable_paths"); continue;
            }
            if raw.len() as u64 > FILE_LIMIT { increment(&mut skipped,"oversized_files"); continue; }
            if raw.contains(&0) { increment(&mut skipped,"binary_files"); continue; }
            let content = match String::from_utf8(raw) {
                Ok(content) => content,
                Err(_) => { increment(&mut skipped,"non_utf8_files"); continue; }
            };
            searched_files += 1;
            for (i,line) in content.lines().enumerate() {
                if !matcher.is_match(line) { continue; }
                if found.len() == limit { reasons.insert("result_limit"); break 'scan; }
                let text: String = line.chars().take(500).collect();
                found.push(json!({"path":relative,"line":i+1,"text_truncated":text.len()<line.len(),"text":text}));
            }
        }
        skipped["excluded_directories"] = excluded.load(Ordering::Relaxed).into();
        let complete = reasons.is_empty() && skipped["unreadable_paths"] == 0;
        let outcome = if !complete { "incomplete" } else if searched_files == 0 {
            "no_searchable_files"
        } else if found.is_empty() { "no_matches_in_scope" } else { "matches" };
        Ok(json!({"ok":true,"matches":found,"bounded":true,"outcome":outcome,
            "scope":{"path":path,"recursive":true,"queries":queries,
                "query_kind":if a.regex {"regex_content"} else {"literal_content"},
                "case_sensitive":a.case_sensitive.unwrap_or(true),"include":a.include,"exclude":a.exclude,
                "respect_ignore_files":!a.include_ignored,"include_hidden":a.include_hidden,
                "excluded_names":if a.include_ignored {vec![".git"]} else {vec![".git","node_modules","target"]},
                "max_file_bytes":FILE_LIMIT,"encoding":"UTF-8","follow_symlinks":false},
            "limit":limit,"scan_limit":scan_limit,"scanned_paths":visited,"searched_files":searched_files,
            "truncated":!reasons.is_empty(),"truncation_reasons":reasons,"skipped":skipped,
            "complete_within_scope":complete,
            "coverage_note":"Completeness covers only the declared searchable scope. Ignored, hidden, filtered, binary, non-UTF8, oversized and linked files are not evidence of absence. Ignore/hidden exclusions are not enumerated."}))
    }).await?
}

#[cfg(test)]
mod tests {
    use super::*;
    async fn search(root: &Path, args: Value) -> Value {
        contents(root, serde_json::from_value(args).unwrap(), 5000)
            .await
            .unwrap()
    }
    #[tokio::test]
    async fn ignore_rules_hidden_files_and_filters_are_independent() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        for dir in ["src", ".work", "generated", ".git", "src/nested"] {
            std::fs::create_dir_all(root.join(dir)).unwrap();
        }
        for file in [
            "src/keep.rs",
            "src/skip.rs",
            "src/page.ts",
            ".work/copy.rs",
            "generated/cache.rs",
            ".hidden.rs",
            ".git/config",
            "src/nested/old.rs",
        ] {
            std::fs::write(root.join(file), "Needle endpoint\n").unwrap();
        }
        std::fs::write(root.join(".ignore"), ".work/\n").unwrap();
        std::fs::write(root.join(".gitignore"), "generated/\n").unwrap();
        std::fs::write(root.join("src/nested/.gitignore"), "old.rs\n").unwrap();
        let result=search(&root,json!({"path":".","queries":["needle","endpoint"],"include":["**/*.rs"],"exclude":["**/skip.rs"]})).await;
        assert_eq!(result["matches"].as_array().unwrap().len(), 1);
        assert_eq!(result["matches"][0]["path"], "src/keep.rs");
        let hidden = search(
            &root,
            json!({"path":".","query":"Needle","include_hidden":true}),
        )
        .await;
        let paths = hidden["matches"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["path"].as_str().unwrap())
            .collect::<Vec<_>>();
        assert!(paths.contains(&".hidden.rs"));
        assert!(!paths.iter().any(|p| p.starts_with(".work/")
            || p.starts_with("generated/")
            || p.starts_with(".git/")
            || p.ends_with("old.rs")));
        let all = search(
            &root,
            json!({"path":".","query":"Needle","include_hidden":true,"include_ignored":true}),
        )
        .await;
        assert_eq!(all["matches"].as_array().unwrap().len(), 7);
        assert!(
            !all["matches"]
                .as_array()
                .unwrap()
                .iter()
                .any(|m| m["path"] == ".git/config")
        );
        assert_eq!(
            search(&root, json!({"path":".work","query":"Needle"})).await["matches"][0]["path"],
            ".work/copy.rs"
        );
    }
    #[tokio::test]
    async fn literal_regex_multi_pattern_and_case_search_have_explicit_coverage() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::write(
            root.join("settings.txt"),
            "host.example\nHOST-other\nsecond\n",
        )
        .unwrap();
        let literal = search(&root, json!({"path":".","query":"host."})).await;
        assert_eq!(literal["matches"].as_array().unwrap().len(), 1);
        let regex=search(&root,json!({"path":".","queries":["^host[.-]","^second$"],"regex":true,"case_sensitive":false})).await;
        assert_eq!(regex["matches"].as_array().unwrap().len(), 3);
        assert_eq!(regex["scope"]["query_kind"], "regex_content");
        assert_eq!(regex["outcome"], "matches");
        assert_eq!(
            search(&root, json!({"path":".","query":"absent"})).await["outcome"],
            "no_matches_in_scope"
        );
    }
    #[tokio::test]
    async fn no_searchable_files_and_incomplete_results_are_distinct() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        std::fs::write(root.join("binary"), b"\0needle").unwrap();
        std::fs::write(root.join("encoded"), [0xff, 0xfe]).unwrap();
        std::fs::write(root.join("large"), vec![b'x'; FILE_LIMIT as usize + 1]).unwrap();
        let empty = search(&root, json!({"path":".","query":"needle"})).await;
        assert_eq!(empty["outcome"], "no_searchable_files");
        assert_eq!(empty["searched_files"], 0);
        assert_eq!(empty["skipped"]["binary_files"], 1);
        let incomplete = contents(
            &root,
            serde_json::from_value(json!({"path":".","query":"needle"})).unwrap(),
            1,
        )
        .await
        .unwrap();
        assert_eq!(incomplete["outcome"], "incomplete");
        assert_eq!(incomplete["truncated"], true);
    }
    #[tokio::test]
    async fn invalid_patterns_and_outside_paths_fail_before_searching() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        for args in [
            json!({"path":"."}),
            json!({"path":".","query":""}),
            json!({"path":".","query":"[","regex":true}),
            json!({"path":".","query":"x","include":["["]}),
            json!({"path":"..","query":"x"}),
            json!({"path":".","queries":vec!["x";17]}),
        ] {
            assert!(
                contents(&root, serde_json::from_value(args.clone()).unwrap(), 5000)
                    .await
                    .is_err(),
                "{args}"
            );
        }
        std::fs::create_dir(root.join(".git")).unwrap();
        assert!(
            contents(
                &root,
                serde_json::from_value(json!({"path":".git","query":"x","include_ignored":true}))
                    .unwrap(),
                5000
            )
            .await
            .is_err()
        );
    }
}
