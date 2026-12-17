//! Shared pure domain rules used by both Mac (Swift `TexoCore`) and Android
//! (Kotlin): Git status/numstat/diff parsing, WebAddress & WebSiteRule,
//! AgentFileCitation, ClaudeContextCompaction, AgentPanelActivity reducer,
//! and HistoryPeerProtocol crypto/account normalization.
use texo_crypto as sync_crypto;
use anyhow::{Context, Result, ensure};
use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use hmac::{Hmac, Mac};
use serde_json::{Map, Value, json};
use sha2::Sha256;
use std::collections::BTreeMap;

// ── Git Status / Numstat / UnifiedDiff ──────────────────────────────────────

fn git_status_for(code: &str) -> Option<&'static str> {
    if code == "??" {
        return Some("untracked");
    }
    let bytes = code.as_bytes();
    for &b in [bytes.get(1), bytes.first()].into_iter().flatten() {
        match b {
            b' ' => continue,
            b'M' | b'T' | b'U' => return Some("modified"),
            b'A' => return Some("added"),
            b'D' => return Some("deleted"),
            b'R' | b'C' => return Some("renamed"),
            _ => continue,
        }
    }
    None
}

pub fn git_parse_status(raw: &str) -> Value {
    let fields: Vec<&str> = raw.split('\0').filter(|s| !s.is_empty()).collect();
    let mut out = Vec::new();
    let mut i = 0;
    while i < fields.len() {
        let entry = fields[i];
        i += 1;
        let bytes = entry.as_bytes();
        if bytes.len() <= 3 || bytes[2] != b' ' {
            continue;
        }
        let code = &entry[..2];
        let path = &entry[3..];
        if code.starts_with('R') || code.starts_with('C') {
            if i < fields.len() {
                i += 1;
            }
            out.push(json!({ "path": path, "status": "renamed" }));
            continue;
        }
        if let Some(status) = git_status_for(code) {
            out.push(json!({ "path": path, "status": status }));
        }
    }
    Value::Array(out)
}

pub fn git_parse_numstat(raw: &str, accumulate: bool) -> Value {
    let mut map: BTreeMap<String, (Option<i64>, Option<i64>)> = BTreeMap::new();
    for line in raw.split('\n') {
        let parts: Vec<&str> = line.splitn(3, '\t').collect();
        if parts.len() != 3 {
            continue;
        }
        let path = parts[2];
        if path.contains(" => ") {
            continue;
        }
        let added = parts[0].parse::<i64>().ok();
        let removed = parts[1].parse::<i64>().ok();
        if accumulate && let Some(existing) = map.get(path).copied() {
            let next_a = added.and_then(|a| existing.0.map(|e| e + a));
            let next_r = removed.and_then(|r| existing.1.map(|e| e + r));
            map.insert(path.to_string(), (next_a, next_r));
        } else {
            map.insert(path.to_string(), (added, removed));
        }
    }
    let mut obj = Map::new();
    for (k, (a, r)) in map {
        obj.insert(k, json!({ "added": a, "removed": r }));
    }
    Value::Object(obj)
}

pub fn git_parse_diff_lines(raw: &str) -> Value {
    let items: Vec<Value> = raw
        .split('\n')
        .map(|line| {
            let kind = if line.starts_with("@@") {
                "hunk"
            } else if line.starts_with("+++")
                || line.starts_with("---")
                || line.starts_with("diff ")
                || line.starts_with("index ")
                || line.starts_with("new file")
                || line.starts_with("deleted file")
                || line.starts_with("similarity ")
                || line.starts_with("rename ")
                || line.starts_with("Binary files")
            {
                "meta"
            } else if line.starts_with('+') {
                "add"
            } else if line.starts_with('-') {
                "remove"
            } else {
                "context"
            };
            json!({ "kind": kind, "text": line })
        })
        .collect();
    Value::Array(items)
}

pub fn inline_diff_spans(old: &str, new: &str) -> (Vec<(usize, usize)>, Vec<(usize, usize)>) {
    let a: Vec<char> = old.chars().collect();
    let b: Vec<char> = new.chars().collect();
    if a == b {
        return (Vec::new(), Vec::new());
    }
    let mut prefix = 0;
    while prefix < a.len() && prefix < b.len() && a[prefix] == b[prefix] {
        prefix += 1;
    }
    let mut suffix = 0;
    while suffix < a.len() - prefix
        && suffix < b.len() - prefix
        && a[a.len() - 1 - suffix] == b[b.len() - 1 - suffix]
    {
        suffix += 1;
    }
    if prefix == 0 && suffix == 0 {
        return (Vec::new(), Vec::new());
    }
    let old_end = a.len() - suffix;
    let new_end = b.len() - suffix;
    let old_spans = if prefix < old_end {
        vec![(prefix, old_end)]
    } else {
        Vec::new()
    };
    let new_spans = if prefix < new_end {
        vec![(prefix, new_end)]
    } else {
        Vec::new()
    };
    (old_spans, new_spans)
}

fn strip_diff_path(raw: &str) -> String {
    let path = raw.split('\t').next().unwrap_or(raw);
    if path == "/dev/null" {
        return path.to_string();
    }
    if let Some(rest) = path.strip_prefix("a/").or_else(|| path.strip_prefix("b/")) {
        return rest.to_string();
    }
    path.to_string()
}

fn parse_hunk_range(raw: &str, sign: char) -> Option<(i64, i64)> {
    let rest = raw.strip_prefix(sign)?;
    let mut parts = rest.split(',');
    let start = parts.next()?.parse::<i64>().ok()?;
    let count = match parts.next() {
        Some(c) => c.parse::<i64>().unwrap_or(1),
        None => 1,
    };
    Some((start, count))
}

fn parse_hunk_header(line: &str) -> Option<(i64, i64, i64, i64, String)> {
    let after_mark = line.strip_prefix("@@ ")?;
    let close = after_mark.find(" @@")?;
    let ranges: Vec<&str> = after_mark[..close].split(' ').filter(|s| !s.is_empty()).collect();
    if ranges.len() != 2 {
        return None;
    }
    let (old_start, old_count) = parse_hunk_range(ranges[0], '-')?;
    let (new_start, new_count) = parse_hunk_range(ranges[1], '+')?;
    let heading = after_mark[close + 3..].trim().to_string();
    Some((old_start, old_count, new_start, new_count, heading))
}

pub fn git_parse_unified_diff(text: &str) -> Value {
    struct DiffLine {
        kind: &'static str,
        text: String,
        old_num: Option<i64>,
        new_num: Option<i64>,
        highlights: Vec<(usize, usize)>,
    }
    struct Hunk {
        old_start: i64,
        old_count: i64,
        new_start: i64,
        new_count: i64,
        heading: String,
        lines: Vec<DiffLine>,
    }
    struct DiffFile {
        old_path: Option<String>,
        new_path: Option<String>,
        is_binary: bool,
        hunks: Vec<Hunk>,
    }

    let mut files: Vec<DiffFile> = Vec::new();
    let mut file: Option<DiffFile> = None;
    let mut hunk: Option<Hunk> = None;
    let mut old_num = 0i64;
    let mut new_num = 0i64;

    let close_hunk = |file: &mut Option<DiffFile>, hunk: &mut Option<Hunk>| {
        if let Some(h) = hunk.take()
            && let Some(f) = file.as_mut()
        {
            f.hunks.push(h);
        }
    };
    let close_file = |files: &mut Vec<DiffFile>, file: &mut Option<DiffFile>, hunk: &mut Option<Hunk>| {
        close_hunk(file, hunk);
        if let Some(f) = file.take()
            && (f.is_binary || !f.hunks.is_empty() || f.new_path.is_some())
        {
            files.push(f);
        }
    };

    for line in text.split('\n') {
        if line.starts_with("diff --git ") {
            close_file(&mut files, &mut file, &mut hunk);
            file = Some(DiffFile {
                old_path: None,
                new_path: None,
                is_binary: false,
                hunks: Vec::new(),
            });
            continue;
        }
        if file.is_none() {
            continue;
        }
        if line.starts_with("Binary files ") || line.starts_with("GIT binary patch") {
            close_hunk(&mut file, &mut hunk);
            if let Some(f) = file.as_mut() {
                f.is_binary = true;
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix("--- ") {
            close_hunk(&mut file, &mut hunk);
            if let Some(f) = file.as_mut() {
                f.old_path = Some(strip_diff_path(rest));
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix("+++ ") {
            close_hunk(&mut file, &mut hunk);
            if let Some(f) = file.as_mut() {
                f.new_path = Some(strip_diff_path(rest));
            }
            continue;
        }
        if line.starts_with("@@") {
            close_hunk(&mut file, &mut hunk);
            if let Some((os, oc, ns, nc, heading)) = parse_hunk_header(line) {
                old_num = os;
                new_num = ns;
                hunk = Some(Hunk {
                    old_start: os,
                    old_count: oc,
                    new_start: ns,
                    new_count: nc,
                    heading,
                    lines: Vec::new(),
                });
            }
            continue;
        }
        let Some(h) = hunk.as_mut() else { continue };
        if line.is_empty() {
            h.lines.push(DiffLine {
                kind: "context",
                text: String::new(),
                old_num: Some(old_num),
                new_num: Some(new_num),
                highlights: Vec::new(),
            });
            old_num += 1;
            new_num += 1;
            continue;
        }
        let mut chars = line.chars();
        let first = chars.next().unwrap();
        let body = chars.as_str().to_string();
        match first {
            '+' => {
                h.lines.push(DiffLine {
                    kind: "added",
                    text: body,
                    old_num: None,
                    new_num: Some(new_num),
                    highlights: Vec::new(),
                });
                new_num += 1;
            }
            '-' => {
                h.lines.push(DiffLine {
                    kind: "removed",
                    text: body,
                    old_num: Some(old_num),
                    new_num: None,
                    highlights: Vec::new(),
                });
                old_num += 1;
            }
            ' ' => {
                h.lines.push(DiffLine {
                    kind: "context",
                    text: body,
                    old_num: Some(old_num),
                    new_num: Some(new_num),
                    highlights: Vec::new(),
                });
                old_num += 1;
                new_num += 1;
            }
            '\\' => {
                h.lines.push(DiffLine {
                    kind: "noNewline",
                    text: body,
                    old_num: None,
                    new_num: None,
                    highlights: Vec::new(),
                });
            }
            _ => continue,
        }
    }
    close_file(&mut files, &mut file, &mut hunk);

    for f in &mut files {
        for h in &mut f.hunks {
            let mut i = 0;
            while i < h.lines.len() {
                if h.lines[i].kind != "removed" {
                    i += 1;
                    continue;
                }
                let mut removed_end = i;
                while removed_end < h.lines.len() && h.lines[removed_end].kind == "removed" {
                    removed_end += 1;
                }
                let mut added_end = removed_end;
                while added_end < h.lines.len() && h.lines[added_end].kind == "added" {
                    added_end += 1;
                }
                let removed_count = removed_end - i;
                let added_count = added_end - removed_end;
                if removed_count > 0 && removed_count == added_count {
                    for k in 0..removed_count {
                        let (old_s, new_s) =
                            inline_diff_spans(&h.lines[i + k].text, &h.lines[removed_end + k].text);
                        h.lines[i + k].highlights = old_s;
                        h.lines[removed_end + k].highlights = new_s;
                    }
                }
                i = added_end.max(i + 1);
            }
        }
    }

    Value::Array(
        files
            .into_iter()
            .map(|f| {
                json!({
                    "oldPath": f.old_path,
                    "newPath": f.new_path,
                    "isBinary": f.is_binary,
                    "hunks": f.hunks.into_iter().map(|h| json!({
                        "oldStart": h.old_start,
                        "oldCount": h.old_count,
                        "newStart": h.new_start,
                        "newCount": h.new_count,
                        "heading": h.heading,
                        "lines": h.lines.into_iter().map(|l| json!({
                            "kind": l.kind,
                            "text": l.text,
                            "oldNumber": l.old_num,
                            "newNumber": l.new_num,
                            "highlights": l.highlights.into_iter().map(|(s, e)| json!([s, e])).collect::<Vec<_>>(),
                        })).collect::<Vec<_>>(),
                    })).collect::<Vec<_>>(),
                })
            })
            .collect(),
    )
}

// ── WebAddress & WebSiteRule ────────────────────────────────────────────────

fn is_path_safe(b: u8) -> bool {
    b.is_ascii_alphanumeric() || b"!$&'()*+,-./:;=@_~".contains(&b)
}

fn escape_file_path(path: &str) -> String {
    let bytes = path.as_bytes();
    let mut out = String::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'%' && i + 2 < bytes.len() && bytes[i + 1].is_ascii_hexdigit() && bytes[i + 2].is_ascii_hexdigit() {
            out.push('%');
            out.push(bytes[i + 1] as char);
            out.push(bytes[i + 2] as char);
            i += 3;
            continue;
        }
        if is_path_safe(b) {
            out.push(b as char);
        } else {
            use std::fmt::Write as _;
            let _ = write!(&mut out, "%{b:02X}");
        }
        i += 1;
    }
    out
}

fn percent_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2]))
        {
            out.push((hi << 4) | lo);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|_| text.to_string())
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

pub fn web_split_url(
    raw: &str,
    home_dir: Option<&str>,
    strip_userinfo: bool,
    expand_local_path: bool,
) -> Value {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return json!({ "url": "about:blank" });
    }
    let normalized = if trimmed.contains("://") || trimmed.starts_with("about:") || trimmed.starts_with("data:") {
        trimmed.to_string()
    } else if expand_local_path && !trimmed.starts_with("//") && (trimmed.starts_with('/') || trimmed == "~" || trimmed.starts_with("~/")) {
        let local = if trimmed.starts_with('/') {
            trimmed.to_string()
        } else if trimmed == "~" {
            home_dir.unwrap_or("~").to_string()
        } else {
            format!("{}{}", home_dir.unwrap_or("~"), &trimmed[1..])
        };
        format!("file://{}", escape_file_path(&local))
    } else {
        let authority = trimmed.split(['/', '?', '#']).next().unwrap_or(trimmed);
        let host_part = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
        let host = host_part.split(':').next().unwrap_or(host_part);
        let local = host == "localhost"
            || host.ends_with(".localhost")
            || host == "127.0.0.1"
            || host == "0.0.0.0";
        format!("{}{trimmed}", if local { "http://" } else { "https://" })
    };

    if !strip_userinfo {
        return json!({ "url": normalized });
    }
    let Some(scheme_pos) = normalized.find("://") else {
        return json!({ "url": normalized });
    };
    let after_scheme = scheme_pos + 3;
    let rest = &normalized[after_scheme..];
    let auth_len = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..auth_len];
    let Some(at) = authority.rfind('@') else {
        return json!({ "url": normalized });
    };
    let userinfo = &authority[..at];
    let mut url = String::with_capacity(normalized.len() - at - 1);
    url.push_str(&normalized[..after_scheme]);
    url.push_str(&normalized[after_scheme + at + 1..]);
    if userinfo.is_empty() {
        return json!({ "url": url });
    }
    let (user_raw, pass_raw) = userinfo.split_once(':').unwrap_or((userinfo, ""));
    json!({
        "url": url,
        "user": percent_decode(user_raw),
        "password": percent_decode(pass_raw),
    })
}

pub fn web_for_display(url: &str) -> String {
    if url == "about:blank" {
        return String::new();
    }
    let mut text = url.strip_prefix("https://").unwrap_or(url).to_string();
    if text.ends_with('/') && text.bytes().filter(|&b| b == b'/').count() == 1 {
        text.pop();
    }
    text
}

pub fn web_site_host(url: &str) -> Option<String> {
    let trimmed = url.trim();
    if trimmed.is_empty() {
        return None;
    }
    let plain_scheme = trimmed.starts_with("about:")
        || trimmed.starts_with("data:")
        || trimmed.starts_with("javascript:");
    if plain_scheme {
        return None;
    }
    let candidate = if trimmed.contains("://") {
        trimmed.to_string()
    } else {
        format!("https://{trimmed}")
    };
    let (_, after) = candidate.split_once("://")?;
    let authority = after.split(['/', '?', '#']).next().unwrap_or(after);
    if authority.is_empty() {
        return None;
    }
    let host_port = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
    let host = if let Some(rest) = host_port.strip_prefix('[') {
        rest.split(']').next()?
    } else {
        host_port.split(':').next()?
    };
    if host.is_empty() || host.contains(char::is_whitespace) {
        return None;
    }
    Some(host.to_ascii_lowercase())
}

pub fn web_site_matches(host: Option<&str>, sites: &[String]) -> bool {
    let Some(host) = host.map(|h| h.to_ascii_lowercase()).filter(|h| !h.is_empty()) else {
        return false;
    };
    sites.iter().any(|entry| {
        let Some(site) = web_site_host(entry) else {
            return false;
        };
        host == site || (host.len() > site.len() + 1 && host.ends_with(&site) && host.as_bytes()[host.len() - site.len() - 1] == b'.')
    })
}

// ── Agent Shared Protocol Helpers ───────────────────────────────────────────

/// Attributes of one complete `prefix{key="JSON string" …}` directive. Anything else on
/// the line, a bare key, an unquoted value or a repeated key makes it plain text.
fn directive_attrs(line: &str, prefix: &str) -> Option<BTreeMap<String, String>> {
    let body = line.strip_prefix(prefix)?.strip_suffix('}')?;
    let mut attrs = BTreeMap::new();
    let chars: Vec<(usize, char)> = body.char_indices().collect();
    let mut idx = 0;
    while idx < chars.len() {
        while idx < chars.len() && chars[idx].1.is_whitespace() {
            idx += 1;
        }
        if idx == chars.len() {
            break;
        }
        let key_start = chars[idx].0;
        while idx < chars.len()
            && (chars[idx].1.is_ascii_alphabetic() || matches!(chars[idx].1, '_' | '-'))
        {
            idx += 1;
        }
        let key_end = if idx < chars.len() { chars[idx].0 } else { body.len() };
        if key_end == key_start {
            return None;
        }
        let key = &body[key_start..key_end];
        while idx < chars.len() && chars[idx].1.is_whitespace() {
            idx += 1;
        }
        if idx >= chars.len() || chars[idx].1 != '=' {
            return None;
        }
        idx += 1;
        while idx < chars.len() && chars[idx].1.is_whitespace() {
            idx += 1;
        }
        if idx >= chars.len() || chars[idx].1 != '"' {
            return None;
        }
        let quote_start = chars[idx].0;
        idx += 1;
        let mut escaped = false;
        while idx < chars.len() {
            let c = chars[idx].1;
            if c == '"' && !escaped {
                break;
            }
            escaped = c == '\\' && !escaped;
            idx += 1;
        }
        if idx >= chars.len() {
            return None;
        }
        let quote_end = chars[idx].0 + 1;
        idx += 1;
        let value: String = serde_json::from_str(&body[quote_start..quote_end]).ok()?;
        if attrs.insert(key.to_string(), value).is_some() {
            return None;
        }
        if idx < chars.len() && !chars[idx].1.is_whitespace() {
            return None;
        }
    }
    Some(attrs)
}

pub fn agent_file_citation_parse(line: &str) -> Option<String> {
    let mut attrs = directive_attrs(line, ":codex-file-citation{")?;
    let path = attrs.remove("path")?;
    if !path.starts_with('/')
        || path.chars().any(|c| matches!(c, '\0' | '\n' | '\r' | '\u{0085}' | '\u{2028}' | '\u{2029}'))
    {
        return None;
    }
    let name = path.trim_end_matches('/').rsplit('/').next().unwrap_or("");
    if name.is_empty() {
        return None;
    }
    Some(path)
}

/// Codex closes one browser activity with a standalone commentary that is exactly
/// `::browser-complete{title="…"}`. Returns the display title; quoted, inline,
/// malformed or empty-title text stays an ordinary message. The phase/agent check
/// belongs to the caller: only Codex commentary events carry this meaning.
pub fn agent_browser_complete_parse(text: &str) -> Option<String> {
    let attrs = directive_attrs(text.trim(), "::browser-complete{")?;
    let title = attrs.get("title")?.split_whitespace().collect::<Vec<_>>().join(" ");
    (!title.is_empty()).then_some(title)
}

pub fn claude_compaction_notice(text: &str) -> Option<&'static str> {
    let mut rest = text.trim();
    for prefix in [
        "This session is being continued from a previous conversation that ran out of context.",
        "The summary below covers the earlier portion of the conversation.",
    ] {
        rest = rest.strip_prefix(prefix)?.trim_start();
    }
    if rest.starts_with("<system-reminder>") {
        let end = rest.find("</system-reminder>")?;
        rest = rest[end + "</system-reminder>".len()..].trim_start();
    }
    let summary = rest.strip_prefix("Summary:")?;
    if summary.trim().is_empty() {
        return None;
    }
    Some("上下文已压缩")
}

pub fn history_peer_account(server: &str, email: &str) -> Result<String> {
    let trimmed = server.trim();
    let (scheme_raw, after) = trimmed.split_once("://").context("invalid server url")?;
    let scheme = scheme_raw.to_ascii_lowercase();
    ensure!(scheme == "http" || scheme == "https", "invalid scheme");
    let without_qf = after.split(['?', '#']).next().unwrap_or(after);
    let (authority, raw_path) = without_qf
        .split_once('/')
        .map_or((without_qf, ""), |(a, p)| (a, p));
    let host_port = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
    let (host, port_opt) = if let Some(rest) = host_port.strip_prefix('[') {
        let (h, after_bracket) = rest.split_once(']').context("invalid ipv6 host")?;
        let port = after_bracket
            .strip_prefix(':')
            .map(|p| p.parse::<u16>())
            .transpose()
            .context("invalid port")?;
        (format!("[{}]", h.to_ascii_lowercase()), port)
    } else if let Some((h, p)) = host_port.rsplit_once(':') {
        let port = p.parse::<u16>().context("invalid port")?;
        (h.to_ascii_lowercase(), Some(port))
    } else {
        (host_port.to_ascii_lowercase(), None)
    };
    ensure!(!host.is_empty(), "empty host");
    let port_str = match port_opt {
        Some(443) if scheme == "https" => String::new(),
        Some(80) if scheme == "http" => String::new(),
        Some(p) => format!(":{p}"),
        None => String::new(),
    };
    let path = raw_path.trim_matches('/');
    let path_part = if path.is_empty() {
        String::new()
    } else {
        format!("/{path}")
    };
    Ok(format!(
        "{scheme}://{host}{port_str}{path_part}\n{}",
        sync_crypto::normalize_email(email)
    ))
}

pub fn history_peer_key(vault_key: &[u8], account: &str) -> [u8; 32] {
    *sync_crypto::hkdf_sha256_32(vault_key, b"coai-context/history-peer/v1", account.as_bytes())
}

pub fn history_peer_name(peer_key: &[u8], device: &str) -> Result<String> {
    let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(peer_key)
        .map_err(|_| anyhow::anyhow!("invalid peer key"))?;
    mac.update(device.as_bytes());
    let bytes = mac.finalize().into_bytes();
    let mut hex = String::with_capacity(32);
    hex.push_str("history-");
    for &b in &bytes[..12] {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    Ok(hex)
}

pub fn agent_panel_activity_apply(state: &Value, event: &Value) -> Value {
    let mut out = state.as_object().cloned().unwrap_or_default();
    let Some(ev_type) = event.get("type").and_then(Value::as_str) else {
        return Value::Object(out);
    };
    let Some(seq) = event.get("seq").and_then(Value::as_u64).filter(|&s| s > 0) else {
        return Value::Object(out);
    };
    if ev_type == "protocol_error"
        && event
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("")
            .contains("replay")
    {
        return Value::Object(out);
    }

    let turn_seq = out.get("turnSequence").and_then(Value::as_u64).unwrap_or(0);
    if matches!(
        ev_type,
        "turn_started"
            | "session_started"
            | "turn_completed"
            | "turn_cancelled"
            | "turn_failed"
            | "protocol_error"
            | "background_started"
            | "background_cleared"
    ) && seq > turn_seq
    {
        out.insert("turnSequence".into(), json!(seq));
        if ev_type == "turn_started" {
            if let Some(ts) = event.get("timestamp_ms").and_then(Value::as_f64) {
                out.insert("startedAtMs".into(), json!(ts));
            } else {
                out.remove("startedAtMs");
            }
        } else {
            out.remove("startedAtMs");
        }
    }

    let cur_seq = out.get("sequence").and_then(Value::as_u64).unwrap_or(0);
    if seq <= cur_seq {
        return Value::Object(out);
    }

    if ev_type == "notice" && event.get("reason").and_then(Value::as_str) == Some("activity_status") {
        let activity = event.get("activity").and_then(Value::as_object);
        out.insert("ongoingSequence".into(), json!(seq));
        if let Some(s) = activity.and_then(|a| a.get("state")).and_then(Value::as_str) {
            out.insert("ongoingState".into(), json!(s));
        } else {
            out.remove("ongoingState");
        }
        if let Some(o) = activity.and_then(|a| a.get("objective")).and_then(Value::as_str) {
            out.insert("ongoingObjective".into(), json!(o));
        } else {
            out.remove("ongoingObjective");
        }
        out.insert("sequence".into(), json!(seq));
        return Value::Object(out);
    }

    if ev_type == "session_started" {
        out.insert("ongoingSequence".into(), json!(seq));
        out.remove("ongoingState");
        out.remove("ongoingObjective");
    }

    if ev_type == "turn_metrics" {
        if let Some(phases) = event.get("phase_ms").and_then(Value::as_object) {
            let mut map = Map::new();
            for (k, v) in phases {
                if let Some(n) = v.as_f64() {
                    map.insert(k.clone(), json!(n));
                }
            }
            out.insert("phaseMilliseconds".into(), Value::Object(map));
        }
        out.insert("sequence".into(), json!(seq));
        return Value::Object(out);
    }

    let has_started = out.get("startedAtMs").and_then(Value::as_f64).is_some();
    let next_phase: Option<&str> = match ev_type {
        "host_power" => {
            let Some(sleeping) = event.get("sleeping").and_then(Value::as_bool) else {
                return Value::Object(out);
            };
            out.insert("hostSleeping".into(), json!(sleeping));
            if !has_started {
                None
            } else if sleeping {
                Some("sleeping")
            } else {
                Some("waiting")
            }
        }
        "tool_started" => Some("tool"),
        "approval_review_started" | "approval_required" => Some("approval"),
        "compaction_started" => Some("compaction"),
        "model_activity" => {
            let Some(name) = event.get("phase").and_then(Value::as_str) else {
                return Value::Object(out);
            };
            if matches!(
                name,
                "waiting"
                    | "reasoning"
                    | "responding"
                    | "tool_arguments"
                    | "retrying"
                    | "waiting_network"
                    | "sleeping"
                    | "tool"
                    | "approval"
                    | "compaction"
            ) {
                Some(name)
            } else {
                return Value::Object(out);
            }
        }
        "turn_started" => {
            out.insert("background".into(), json!(false));
            Some("waiting")
        }
        "reasoning_delta" => {
            if event.get("text").and_then(Value::as_str).unwrap_or("").is_empty() {
                return Value::Object(out);
            }
            Some("reasoning")
        }
        "reasoning_message" | "assistant_message" => {
            if event.get("streaming").and_then(Value::as_bool) != Some(true)
                || event.get("text").and_then(Value::as_str).unwrap_or("").is_empty()
            {
                return Value::Object(out);
            }
            if ev_type == "reasoning_message" {
                Some("reasoning")
            } else {
                Some("responding")
            }
        }
        "assistant_delta" => {
            if event.get("text").and_then(Value::as_str).unwrap_or("").is_empty() {
                return Value::Object(out);
            }
            Some("responding")
        }
        "turn_completed" => {
            let bg = event.get("background").and_then(Value::as_bool) == Some(true);
            out.insert("background".into(), json!(bg));
            None
        }
        "background_started" => {
            out.insert("background".into(), json!(true));
            None
        }
        "session_started" | "turn_cancelled" | "turn_failed" | "background_cleared" | "protocol_error" => {
            out.insert("background".into(), json!(false));
            None
        }
        "tool_requested" => None,
        _ => return Value::Object(out),
    };

    out.insert("sequence".into(), json!(seq));
    let sleeping = out.get("hostSleeping").and_then(Value::as_bool) == Some(true);
    let final_phase = if sleeping && has_started {
        Some("sleeping")
    } else {
        next_phase
    };
    if let Some(p) = final_phase {
        out.insert("phase".into(), json!(p));
    } else {
        out.remove("phase");
    }
    if let Some(a) = event.get("attempt").and_then(Value::as_i64) {
        out.insert("attempt".into(), json!(a));
    } else {
        out.remove("attempt");
    }
    if let Some(na) = event.get("next_attempt").and_then(Value::as_i64) {
        out.insert("nextAttempt".into(), json!(na));
    } else {
        out.remove("nextAttempt");
    }
    Value::Object(out)
}

pub fn dispatch(method: &str, input: &Value) -> Result<Option<Value>> {
    let value = match method {
        "git_parse_status" => git_parse_status(input["raw"].as_str().context("missing raw")?),
        "git_parse_numstat" => git_parse_numstat(
            input["raw"].as_str().context("missing raw")?,
            input["accumulate"].as_bool().unwrap_or(false),
        ),
        "git_parse_diff_lines" => {
            git_parse_diff_lines(input["raw"].as_str().context("missing raw")?)
        }
        "git_parse_unified_diff" => {
            git_parse_unified_diff(input["text"].as_str().context("missing text")?)
        }
        "git_inline_diff_spans" => {
            let old = input["old"].as_str().context("missing old")?;
            let new = input["new"].as_str().context("missing new")?;
            let (o, n) = inline_diff_spans(old, new);
            json!({
                "old": o.into_iter().map(|(s, e)| json!([s, e])).collect::<Vec<_>>(),
                "new": n.into_iter().map(|(s, e)| json!([s, e])).collect::<Vec<_>>(),
            })
        }
        "web_split_url" => web_split_url(
            input["raw"].as_str().context("missing raw")?,
            input["homeDir"].as_str(),
            input["stripUserInfo"].as_bool().unwrap_or(true),
            input["expandLocalPath"].as_bool().unwrap_or(true),
        ),
        "web_for_display" => json!(web_for_display(input["url"].as_str().context("missing url")?)),
        "web_site_host" => json!(web_site_host(input["url"].as_str().context("missing url")?)),
        "web_site_matches" => {
            let sites: Vec<String> = input["sites"]
                .as_array()
                .into_iter()
                .flatten()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect();
            let host = if let Some(u) = input.get("url").and_then(Value::as_str) {
                web_site_host(u)
            } else {
                input.get("host").and_then(Value::as_str).map(str::to_string)
            };
            json!(web_site_matches(host.as_deref(), &sites))
        }
        "agent_file_citation_parse" => json!(agent_file_citation_parse(
            input["line"].as_str().context("missing line")?,
        )),
        "agent_browser_complete_parse" => json!(agent_browser_complete_parse(
            input["text"].as_str().context("missing text")?,
        )),
        "claude_compaction_notice" => json!(claude_compaction_notice(
            input["text"].as_str().context("missing text")?,
        )),
        "agent_panel_activity_apply" => {
            agent_panel_activity_apply(&input["state"], &input["event"])
        }
        "history_peer_account" => json!(history_peer_account(
            input["server"].as_str().context("missing server")?,
            input["email"].as_str().context("missing email")?,
        )?),
        "history_peer_key" => {
            let vault_key = B64
                .decode(input["vaultKey"].as_str().context("missing vaultKey")?)
                .context("invalid vaultKey")?;
            let account = input["account"].as_str().context("missing account")?;
            json!(B64.encode(history_peer_key(&vault_key, account)))
        }
        "history_peer_name" => {
            let key = B64
                .decode(input["key"].as_str().context("missing key")?)
                .context("invalid key")?;
            let device = input["device"].as_str().context("missing device")?;
            json!(history_peer_name(&key, device)?)
        }
        _ => return Ok(None),
    };
    Ok(Some(value))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn git_status_and_unified_diff_parse_accurately() {
        let status = git_parse_status(" M a.rs\0R  new.rs\0old.rs\0?? c.txt\0");
        let arr = status.as_array().unwrap();
        assert_eq!(arr.len(), 3);
        assert_eq!(arr[0], json!({"path": "a.rs", "status": "modified"}));
        assert_eq!(arr[1], json!({"path": "new.rs", "status": "renamed"}));
        assert_eq!(arr[2], json!({"path": "c.txt", "status": "untracked"}));

        let diff = "diff --git a/foo.txt b/foo.txt\n--- a/foo.txt\n+++ b/foo.txt\n@@ -1,2 +1,2 @@ fn x()\n-hello world\n+hello rust\n same\n";
        let files = git_parse_unified_diff(diff);
        let f = &files.as_array().unwrap()[0];
        assert_eq!(f["newPath"], "foo.txt");
        let lines = f["hunks"][0]["lines"].as_array().unwrap();
        assert_eq!(lines[0]["highlights"], json!([[6, 11]]));
        assert_eq!(lines[1]["highlights"], json!([[6, 10]]));
    }

    #[test]
    fn web_address_matches_cross_platform_rules() {
        let split = web_split_url("https://user:p%40ss@example.com/a", None, true, true);
        assert_eq!(split["url"], "https://example.com/a");
        assert_eq!(split["user"], "user");
        assert_eq!(split["password"], "p@ss");
        assert_eq!(web_split_url("localhost:3000", None, true, true)["url"], "http://localhost:3000");
        assert_eq!(web_for_display("https://example.com/"), "example.com");
        assert!(web_site_matches(Some("www.bilibili.com"), &["https://bilibili.com/video".into()]));
        assert!(!web_site_matches(Some("notbilibili.com"), &["bilibili.com".into()]));
    }

    #[test]
    fn browser_complete_shared_cases() {
        #[derive(serde::Deserialize)]
        struct Case { name: String, text: String, title: Option<String> }
        let cases: Vec<Case> = serde_json::from_str(include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../app/Tests/TexoCoreTests/Fixtures/CodexBrowserActivity/cases.json"
        ))).unwrap();
        assert!(cases.len() >= 10);
        for case in cases {
            assert_eq!(agent_browser_complete_parse(&case.text), case.title, "{}", case.name);
        }
    }

    #[test]
    fn agent_helpers_work() {
        assert_eq!(
            agent_file_citation_parse(r#":codex-file-citation{path="/tmp/a.pdf"}"#),
            Some("/tmp/a.pdf".into())
        );
        assert_eq!(
            claude_compaction_notice(
                "This session is being continued from a previous conversation that ran out of context.\n\
                 The summary below covers the earlier portion of the conversation.\n\
                 Summary: done"
            ),
            Some("上下文已压缩")
        );
    }
}
