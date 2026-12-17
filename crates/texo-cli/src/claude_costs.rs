//!
//!
//!
//!
//!
//!
//!
//!
//!
//!

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde_json::Value;

pub type Costs = BTreeMap<String, f64>;
pub type Table = BTreeMap<String, Costs>;

#[derive(Debug, Default, Clone)]
pub struct Scan {
    pub models: Table,
    versions: BTreeMap<String, u32>,
    ///
    pub current: BTreeMap<String, String>,
}

const CHUNK: usize = 8 * 1024 * 1024;
const OVERLAP: usize = 64 * 1024;
const LOOKBACK: usize = 4 * 1024;

const MARKER: &[u8] = b"effort_cost_index:{";
const VERSION_MARKER: &[u8] = b"VERSION:\"";
const VERSION_ENOUGH: u32 = 32;

pub async fn scan_all(bin: &str) -> Scan {
    let Some(path) = resolve(bin) else {
        tracing::debug!(%bin, "Claude executable not found; effort menu will not show quota multipliers");
        return Scan::default();
    };
    let scanned = tokio::task::spawn_blocking(move || scan(&path)).await.unwrap_or_default();
    if scanned.models.is_empty() {
        tracing::debug!("Could not extract effort_cost_index from Claude executable");
    }
    scanned
}

///
///
pub fn default_model(scan: &Scan, settings: &Path) -> Option<String> {
    let raw = std::fs::read(settings).ok()?;
    let value: Value = serde_json::from_slice(&raw).ok()?;
    let wanted = base_model(value.get("model")?.as_str()?).to_string();
    if scan.models.contains_key(&wanted) {
        return Some(wanted);
    }
    scan.current.get(&wanted).cloned()
}

pub fn config_dir() -> PathBuf {
    std::env::var_os("CLAUDE_CONFIG_DIR")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".claude")))
        .unwrap_or_else(|| PathBuf::from("/tmp"))
}

pub fn settings_path() -> PathBuf {
    config_dir().join("settings.json")
}

///
///
fn resolve(bin: &str) -> Option<PathBuf> {
    resolve_with(bin, std::env::var_os("PATH"))
}

fn resolve_with(bin: &str, path_var: Option<std::ffi::OsString>) -> Option<PathBuf> {
    resolve_with_home(bin, path_var, std::env::var_os("HOME").as_deref().map(Path::new))
}

fn resolve_with_home(bin: &str, path_var: Option<std::ffi::OsString>, home: Option<&Path>) -> Option<PathBuf> {
    if bin.contains('/') {
        let path = PathBuf::from(bin);
        return path.is_file().then_some(path);
    }
    let in_path = path_var.and_then(|paths| {
        std::env::split_paths(&paths)
            .map(|dir| dir.join(bin))
            .find(|candidate| candidate.is_file())
    });
    if in_path.is_some() {
        return in_path;
    }
    let mut candidates = vec![
        PathBuf::from("/opt/homebrew/bin").join(bin),
        PathBuf::from("/usr/local/bin").join(bin),
    ];
    if let Some(home) = home {
        candidates.push(home.join(".claude").join("local").join(bin));
        candidates.push(home.join(".local").join("bin").join(bin));
        candidates.push(home.join("bin").join(bin));
    }
    candidates.into_iter().find(|candidate| candidate.is_file())
}

impl Scan {
    pub fn version(&self) -> Option<&str> {
        self.versions.iter().max_by_key(|(_, count)| **count).map(|(text, _)| text.as_str())
    }
}

fn scan(path: &Path) -> Scan {
    use std::io::Read;
    let Ok(mut file) = std::fs::File::open(path) else { return Scan::default() };
    let mut scanned = Scan::default();
    let mut buffer = vec![0u8; CHUNK];
    let mut carry: Vec<u8> = Vec::new();
    loop {
        let read = match file.read(&mut buffer) {
            Ok(0) => break,
            Ok(n) => n,
            Err(_) => break,
        };
        let mut window = std::mem::take(&mut carry);
        window.extend_from_slice(&buffer[..read]);
        harvest(&window, &mut scanned);
        let keep = window.len().saturating_sub(OVERLAP);
        carry = window[keep..].to_vec();
    }
    scanned
}

fn harvest(window: &[u8], scan: &mut Scan) {
    if scan.versions.values().copied().max().unwrap_or(0) < VERSION_ENOUGH {
        count_versions(window, &mut scan.versions);
    }
    let mut from = 0;
    while let Some(offset) = find(&window[from..], MARKER) {
        let at = from + offset;
        from = at + MARKER.len();
        let Some(costs) = parse_costs(&window[from..]) else { continue };
        let Some(entry) = entry_before(&window[..at]) else { continue };
        if let Some(family) = &entry.family {
            let better = match scan.current.get(family) {
                Some(seen) => version_of(&entry.id) > version_of(seen),
                None => true,
            };
            if better {
                scan.current.insert(family.clone(), entry.id.clone());
            }
        }
        scan.models.entry(entry.id).or_insert(costs);
    }
}

fn count_versions(window: &[u8], tally: &mut BTreeMap<String, u32>) {
    let mut from = 0;
    while let Some(offset) = find(&window[from..], VERSION_MARKER) {
        let at = from + offset + VERSION_MARKER.len();
        from = at;
        let Some(end) = window[at..].iter().take(32).position(|b| *b == b'"') else { continue };
        let Ok(text) = std::str::from_utf8(&window[at..at + end]) else { continue };
        if version_shaped(text) {
            *tally.entry(text.to_string()).or_default() += 1;
        }
    }
}

fn version_shaped(text: &str) -> bool {
    text.split('.').count() >= 2
        && text.split('.').all(|part| !part.is_empty() && part.chars().all(|c| c.is_ascii_digit()))
}

fn version_of(id: &str) -> Vec<u32> {
    id.split('-').filter_map(|part| part.parse::<u32>().ok()).collect()
}

struct Entry {
    id: String,
    family: Option<String>,
}

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

fn parse_costs(rest: &[u8]) -> Option<Costs> {
    let end = rest.iter().position(|b| *b == b'}')?;
    let body = std::str::from_utf8(&rest[..end]).ok()?;
    let mut costs = Costs::new();
    for pair in body.split(',') {
        let (level, value) = pair.split_once(':')?;
        let level = level.trim().trim_matches('"');
        if level.is_empty() || !level.chars().all(|c| c.is_ascii_lowercase()) {
            return None;
        }
        costs.insert(level.to_string(), value.trim().parse::<f64>().ok()?);
    }
    (!costs.is_empty()).then_some(costs)
}

fn entry_before(head: &[u8]) -> Option<Entry> {
    let start = head.len().saturating_sub(LOOKBACK);
    let region = &head[start..];
    let mut at = None;
    let mut from = 0;
    while let Some(offset) = find(&region[from..], b"id:\"") {
        at = Some(from + offset);
        from += offset + 4;
    }
    let at = at? + 4;
    let end = region[at..].iter().position(|b| *b == b'"')?;
    let id = std::str::from_utf8(&region[at..at + end]).ok()?;
    if !id.starts_with("claude-") {
        return None;
    }
    let body = &region[at + end..];
    Some(Entry { id: id.to_string(), family: quoted_after(body, b"family:\"") })
}

fn quoted_after(body: &[u8], key: &[u8]) -> Option<String> {
    let at = find(body, key)? + key.len();
    let end = body[at..].iter().position(|b| *b == b'"')?;
    std::str::from_utf8(&body[at..at + end]).ok().map(str::to_string)
}

pub fn base_model(id: &str) -> &str {
    id.split_once('[').map_or(id, |(base, _)| base)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_model_entry_yields_its_cost_ladder() {
        let blob = br#"...{id:"claude-opus-5",family:"opus",display_name:"Opus 5",default_effort:"high",effort_cost_index:{low:0.67,medium:0.76,high:1,xhigh:1.6,max:1.7},image_limits:{}}"#;
        let mut scanned = Scan::default();
        harvest(blob, &mut scanned);
        assert_eq!(scanned.models["claude-opus-5"]["max"], 1.7);
        assert_eq!(scanned.models["claude-opus-5"]["high"], 1.0);
        assert_eq!(scanned.current["opus"], "claude-opus-5", "族名要落到具体 id");
    }

    #[test]
    fn junk_is_skipped_instead_of_guessed() {
        let mut scanned = Scan::default();
        harvest(br#"effort_cost_index:{low:0.5}"#, &mut scanned);
        harvest(br#"id:"claude-x",effort_cost_index:{low:vv}"#, &mut scanned);
        harvest(br#"id:"gpt-9",effort_cost_index:{low:0.5}"#, &mut scanned);
        assert!(scanned.models.is_empty(), "{:?}", scanned.models);
    }

    #[test]
    #[ignore = "requires plain-JS claude binary; claude >= 2.1.339 uses compiled JSC bytecode"]
    fn the_real_binary_still_parses() {
        let bin = std::env::var("TEXO_CLAUDE_BIN").unwrap_or_else(|_| "claude".into());
        let Some(path) = resolve(&bin) else {
            println!("跳过：这台机器上找不到 claude");
            return;
        };
        let scanned = scan(&path);
        assert!(!scanned.models.is_empty(), "从 {} 里一条都没抽到 —— 它多半换了打包格式", path.display());
        assert!(!scanned.current.is_empty(), "一个族名都没解出来");
        assert!(
            scanned.version().is_some(),
            "从 {} 里没抽到 VERSION —— 模型目录就没法按本机版本过滤了",
            path.display()
        );
        println!("claude 版本：{:?}（各家计数 {:?}）", scanned.version(), scanned.versions);
        println!("族名落点：{:?}", scanned.current);
        for (model, costs) in &scanned.models {
            assert_eq!(costs.get("high"), Some(&1.0), "{model} 的基准档不是 high=1，表的含义变了");
            println!("{model}: {costs:?}");
        }
    }

    #[test]
    fn the_version_comes_out_of_the_same_pass() {
        let mut scanned = Scan::default();
        harvest(br#"code.claude.com/docs/en/overview",VERSION:"2.1.280",FEEDBACK"#, &mut scanned);
        assert_eq!(scanned.version(), Some("2.1.280"));
    }

    #[test]
    fn the_most_repeated_version_wins() {
        let mut scanned = Scan::default();
        harvest(br#"VERSION:"2.0.0" VERSION:"2.1.280" VERSION:"2.1.280""#, &mut scanned);
        assert_eq!(scanned.version(), Some("2.1.280"), "不能被先出现的那个骗走");
    }

    #[test]
    fn a_version_that_is_not_a_version_is_dropped() {
        let mut scanned = Scan::default();
        harvest(br#"VERSION:"dev" VERSION:"" VERSION:"x-ms-httpver" VERSION:"2020-06-01""#, &mut scanned);
        assert_eq!(scanned.version(), None, "不是数字点数字的一个都不要");
    }

    #[test]
    fn a_gui_path_still_finds_claude() {
        let home = tempfile::tempdir().unwrap();
        let bin = format!("texo-private-claude-{}", std::process::id());
        let expected = home.path().join(".local/bin").join(&bin);
        std::fs::create_dir_all(expected.parent().unwrap()).unwrap();
        std::fs::write(&expected, b"private resolver fixture; never executed").unwrap();
        let minimal = Some(std::ffi::OsString::from("/usr/bin:/bin:/usr/sbin:/sbin"));
        assert_eq!(
            resolve_with_home(&bin, minimal, Some(home.path())), Some(expected),
            "GUI 那种最小 PATH 下没兜住 claude —— 面板上就会一个倍数都没有"
        );
    }

    #[test]
    fn a_family_resolves_to_its_newest_version() {
        assert!(version_of("claude-opus-5") > version_of("claude-opus-4-8"));
        assert!(version_of("claude-fable-5-1") > version_of("claude-fable-5"));
        assert!(version_of("claude-sonnet-5") > version_of("claude-sonnet-4-6"));
    }

    #[test]
    fn variant_suffixes_fall_back_to_the_base_model() {
        assert_eq!(base_model("claude-opus-5[1m]"), "claude-opus-5");
        assert_eq!(base_model("claude-sonnet-5"), "claude-sonnet-5");
    }
}
