//! Shared Markdown live-preview syntax parser, word/line metrics, and smart
//! editing commands operating in exact UTF-16 code units for Mac (NSString)
//! and Android (Kotlin String).
use anyhow::{Context, Result, bail};
use serde_json::{Value, json};

fn to_utf16(s: &str) -> Vec<u16> {
    s.encode_utf16().collect()
}

fn from_utf16(units: &[u16]) -> String {
    String::from_utf16_lossy(units)
}

fn replace_utf16(units: &[u16], start: usize, end: usize, replacement: &str) -> String {
    let mut out = Vec::with_capacity(units.len() - (end - start) + replacement.len());
    out.extend_from_slice(&units[..start]);
    out.extend(replacement.encode_utf16());
    out.extend_from_slice(&units[end..]);
    from_utf16(&out)
}

fn is_cjk(cp: u32) -> bool {
    matches!(
        cp,
        0x4E00..=0x9FFF
            | 0x3400..=0x4DBF
            | 0x20000..=0x2A6DF
            | 0x3040..=0x309F
            | 0x30A0..=0x30FF
            | 0xAC00..=0xD7AF
    )
}

pub fn stats(text: &str) -> Value {
    let utf16_len = text.encode_utf16().count();
    let characters = text.chars().count();
    let lines = if text.is_empty() {
        1
    } else {
        text.bytes().filter(|&b| b == b'\n').count() + 1
    };
    let mut words = 0usize;
    let mut in_latin = false;
    for ch in text.chars() {
        if is_cjk(ch as u32) {
            if in_latin {
                words += 1;
                in_latin = false;
            }
            words += 1;
        } else if ch.is_alphanumeric() || ch == '_' || ch == '\'' {
            in_latin = true;
        } else if in_latin {
            words += 1;
            in_latin = false;
        }
    }
    if in_latin {
        words += 1;
    }
    json!({
        "words": words,
        "characters": characters,
        "utf16Length": utf16_len,
        "lines": lines,
    })
}

fn parse_opening_fence(line: &[u16]) -> Option<(u16, usize, String)> {
    let mut i = 0;
    while i < line.len() && line[i] == 0x20 {
        i += 1;
    }
    if i > 3 || i >= line.len() {
        return None;
    }
    let ch = line[i];
    if ch != 0x60 && ch != 0x7E {
        return None;
    }
    let mut count = 0;
    while i + count < line.len() && line[i + count] == ch {
        count += 1;
    }
    if count < 3 {
        return None;
    }
    let rest = from_utf16(&line[i + count..]).trim().to_string();
    if ch == 0x60 && rest.contains('`') {
        return None;
    }
    Some((ch, count, rest))
}

fn is_closing_fence(line: &[u16], fence_char: u16, min_len: usize) -> bool {
    let mut i = 0;
    while i < line.len() && line[i] == 0x20 {
        i += 1;
    }
    if i > 3 || i >= line.len() {
        return false;
    }
    let mut count = 0;
    while i + count < line.len() && line[i + count] == fence_char {
        count += 1;
    }
    if count < min_len {
        return false;
    }
    line[i + count..].iter().all(|&c| c == 0x20 || c == 0x09)
}

#[derive(Clone, Debug)]
enum LineKind {
    Paragraph,
    Heading {
        level: usize,
        marker_start: usize,
        marker_end: usize,
    },
    Blockquote {
        marker_start: usize,
        marker_end: usize,
        depth: usize,
    },
    BulletList {
        marker_start: usize,
        marker_end: usize,
        indent: usize,
    },
    OrderedList {
        marker_start: usize,
        marker_end: usize,
        indent: usize,
    },
    TaskList {
        marker_start: usize,
        marker_end: usize,
        checkbox_start: usize,
        checkbox_end: usize,
        checked: bool,
        indent: usize,
    },
    CodeFence {
        opening: bool,
        language: Option<String>,
    },
    CodeLine,
    HorizontalRule,
    TableRow,
}

#[derive(Clone, Debug)]
struct LineBlock {
    start: usize,
    content_end: usize,
    full_end: usize,
    kind: LineKind,
}

fn classify_line(line: &[u16], line_start: usize) -> LineKind {
    let len = line.len();
    if len == 0 {
        return LineKind::Paragraph;
    }
    let mut idx = 0;
    let mut indent_spaces = 0usize;
    while idx < len {
        match line[idx] {
            0x20 => {
                indent_spaces += 1;
                idx += 1;
            }
            0x09 => {
                indent_spaces += 2;
                idx += 1;
            }
            _ => break,
        }
    }
    if idx >= len {
        return LineKind::Paragraph;
    }
    let first = line[idx];

    if indent_spaces <= 3 && matches!(first, 0x2D | 0x2A | 0x5F) {
        let mut count = 0;
        let mut valid = true;
        for &c in &line[idx..] {
            if c == first {
                count += 1;
            } else if c != 0x20 && c != 0x09 {
                valid = false;
                break;
            }
        }
        if valid && count >= 3 {
            return LineKind::HorizontalRule;
        }
    }

    if indent_spaces <= 3 && first == 0x23 {
        let mut hashes = 0;
        while idx + hashes < len && line[idx + hashes] == 0x23 && hashes < 7 {
            hashes += 1;
        }
        if (1..=6).contains(&hashes) {
            let after = idx + hashes;
            if after < len && (line[after] == 0x20 || line[after] == 0x09) {
                return LineKind::Heading {
                    level: hashes,
                    marker_start: line_start + idx,
                    marker_end: line_start + after + 1,
                };
            }
        }
    }

    if indent_spaces <= 3 && first == 0x3E {
        let mut j = idx;
        let mut depth = 0;
        while j < len && line[j] == 0x3E {
            depth += 1;
            j += 1;
            if j < len && line[j] == 0x20 {
                j += 1;
            }
            while j < len && line[j] == 0x20 && j + 1 < len && line[j + 1] == 0x3E {
                j += 1;
            }
        }
        return LineKind::Blockquote {
            marker_start: line_start + idx,
            marker_end: line_start + j,
            depth,
        };
    }

    let indent_level = indent_spaces / 2;

    if matches!(first, 0x2D | 0x2A | 0x2B)
        && idx + 1 < len
        && (line[idx + 1] == 0x20 || line[idx + 1] == 0x09)
    {
        let box_start = idx + 2;
        if box_start + 2 < len && line[box_start] == 0x5B && line[box_start + 2] == 0x5D {
            let state = line[box_start + 1];
            let after_box = box_start + 3;
            let valid_after =
                after_box == len || line[after_box] == 0x20 || line[after_box] == 0x09;
            if valid_after && matches!(state, 0x20 | 0x78 | 0x58) {
                let marker_end = if after_box < len {
                    after_box + 1
                } else {
                    after_box
                };
                return LineKind::TaskList {
                    marker_start: line_start + idx,
                    marker_end: line_start + marker_end,
                    checkbox_start: line_start + box_start,
                    checkbox_end: line_start + box_start + 3,
                    checked: state != 0x20,
                    indent: indent_level,
                };
            }
        }
        return LineKind::BulletList {
            marker_start: line_start + idx,
            marker_end: line_start + idx + 2,
            indent: indent_level,
        };
    }

    if (0x30..=0x39).contains(&first) {
        let mut j = idx;
        while j < len && (0x30..=0x39).contains(&line[j]) && (j - idx) < 9 {
            j += 1;
        }
        if j > idx
            && j + 1 < len
            && (line[j] == 0x2E || line[j] == 0x29)
            && (line[j + 1] == 0x20 || line[j + 1] == 0x09)
        {
            return LineKind::OrderedList {
                marker_start: line_start + idx,
                marker_end: line_start + j + 2,
                indent: indent_level,
            };
        }
    }

    if first == 0x7C {
        let trimmed_str = from_utf16(line);
        let trimmed = trimmed_str.trim_matches(|c| c == ' ' || c == '\t');
        if trimmed.len() >= 2 && trimmed[1..].contains('|') {
            return LineKind::TableRow;
        }
    }

    LineKind::Paragraph
}

fn is_word_u16(c: u16) -> bool {
    (0x30..=0x39).contains(&c) || (0x41..=0x5A).contains(&c) || (0x61..=0x7A).contains(&c)
}

fn find_code_close(units: &[u16], start: usize, end: usize, ticks: usize) -> Option<usize> {
    let mut j = start;
    while j < end {
        if units[j] == 0x60 {
            let mut run = 0;
            while j + run < end && units[j + run] == 0x60 {
                run += 1;
            }
            if run == ticks {
                return Some(j);
            }
            j += run;
        } else {
            j += 1;
        }
    }
    None
}

fn parse_delimited(
    units: &[u16],
    start: usize,
    end: usize,
    ch: u16,
    count: usize,
    kind: &'static str,
    require_word_boundary: bool,
) -> Option<Value> {
    let content_start = start + count;
    if content_start >= end {
        return None;
    }
    let first_inner = units[content_start];
    if first_inner == 0x20 || first_inner == 0x09 || first_inner == ch {
        return None;
    }
    let mut j = content_start;
    while j + count <= end {
        if units[j] == 0x5C && j + 1 < end {
            j += 2;
            continue;
        }
        if units[j] == 0x60 {
            let mut ticks = 0;
            while j + ticks < end && units[j + ticks] == 0x60 {
                ticks += 1;
            }
            if let Some(close) = find_code_close(units, j + ticks, end, ticks) {
                j = close + ticks;
                continue;
            }
        }
        if units[j..j + count].iter().all(|&u| u == ch) {
            let prev = units[j - 1];
            let after_idx = j + count;
            let boundary_ok =
                !require_word_boundary || after_idx >= end || !is_word_u16(units[after_idx]);
            if j > content_start && prev != 0x20 && prev != 0x09 && boundary_ok {
                return Some(json!({
                    "kind": kind,
                    "fullStart": start,
                    "fullEnd": after_idx,
                    "openEnd": content_start,
                    "closeStart": j,
                }));
            }
        }
        j += 1;
    }
    None
}

fn parse_link(units: &[u16], start: usize, end: usize) -> Option<Value> {
    let mut j = start + 1;
    let mut bracket_depth = 1usize;
    while j < end && bracket_depth > 0 {
        let c = units[j];
        if c == 0x5C && j + 1 < end {
            j += 2;
            continue;
        }
        if c == 0x5B {
            bracket_depth += 1;
        } else if c == 0x5D {
            bracket_depth -= 1;
            if bracket_depth == 0 {
                break;
            }
        }
        j += 1;
    }
    if bracket_depth != 0 || j <= start + 1 || j + 1 >= end || units[j + 1] != 0x28 {
        return None;
    }
    let close_bracket = j;
    let mut k = close_bracket + 2;
    let mut paren_depth = 1usize;
    while k < end && paren_depth > 0 {
        let c = units[k];
        if c == 0x5C && k + 1 < end {
            k += 2;
            continue;
        }
        if c == 0x28 {
            paren_depth += 1;
        } else if c == 0x29 {
            paren_depth -= 1;
            if paren_depth == 0 {
                break;
            }
        } else if c == 0x0A || c == 0x0D {
            return None;
        }
        k += 1;
    }
    if paren_depth != 0 {
        return None;
    }
    let url = from_utf16(&units[close_bracket + 2..k]).trim().to_string();
    Some(json!({
        "kind": "link",
        "url": url,
        "fullStart": start,
        "fullEnd": k + 1,
        "openEnd": start + 1,
        "closeStart": close_bracket,
    }))
}

fn parse_inlines(units: &[u16], start: usize, end: usize) -> Vec<Value> {
    let mut spans = Vec::new();
    let mut i = start;
    while i < end {
        let c = units[i];
        if c == 0x5C && i + 1 < end {
            i += 2;
            continue;
        }
        if c == 0x60 {
            let mut ticks = 0;
            while i + ticks < end && units[i + ticks] == 0x60 {
                ticks += 1;
            }
            let content_start = i + ticks;
            if let Some(close_loc) = find_code_close(units, content_start, end, ticks)
                && close_loc > content_start
            {
                let full_end = close_loc + ticks;
                spans.push(json!({
                    "kind": "inlineCode",
                    "fullStart": i,
                    "fullEnd": full_end,
                    "openEnd": content_start,
                    "closeStart": close_loc,
                }));
                i = full_end;
                continue;
            }
            i += ticks;
            continue;
        }
        if c == 0x5B
            && let Some(link) = parse_link(units, i, end)
        {
            i = link["fullEnd"].as_u64().unwrap() as usize;
            spans.push(link);
            continue;
        }
        if c == 0x7E
            && i + 1 < end
            && units[i + 1] == 0x7E
            && let Some(span) = parse_delimited(units, i, end, 0x7E, 2, "strikethrough", false)
        {
            i = span["fullEnd"].as_u64().unwrap() as usize;
            spans.push(span);
            continue;
        }
        if c == 0x3D
            && i + 1 < end
            && units[i + 1] == 0x3D
            && let Some(span) = parse_delimited(units, i, end, 0x3D, 2, "highlight", false)
        {
            i = span["fullEnd"].as_u64().unwrap() as usize;
            spans.push(span);
            continue;
        }
        if c == 0x2A {
            if i + 2 < end
                && units[i + 1] == 0x2A
                && units[i + 2] == 0x2A
                && let Some(span) = parse_delimited(units, i, end, 0x2A, 3, "boldItalic", false)
            {
                i = span["fullEnd"].as_u64().unwrap() as usize;
                spans.push(span);
                continue;
            }
            if i + 1 < end
                && units[i + 1] == 0x2A
                && let Some(span) = parse_delimited(units, i, end, 0x2A, 2, "bold", false)
            {
                i = span["fullEnd"].as_u64().unwrap() as usize;
                spans.push(span);
                continue;
            }
            if let Some(span) = parse_delimited(units, i, end, 0x2A, 1, "italic", false) {
                i = span["fullEnd"].as_u64().unwrap() as usize;
                spans.push(span);
                continue;
            }
        }
        if c == 0x5F {
            let prev_is_word = i > start && is_word_u16(units[i - 1]);
            if !prev_is_word {
                if i + 1 < end
                    && units[i + 1] == 0x5F
                    && let Some(span) = parse_delimited(units, i, end, 0x5F, 2, "bold", true)
                {
                    i = span["fullEnd"].as_u64().unwrap() as usize;
                    spans.push(span);
                    continue;
                }
                if let Some(span) = parse_delimited(units, i, end, 0x5F, 1, "italic", true) {
                    i = span["fullEnd"].as_u64().unwrap() as usize;
                    spans.push(span);
                    continue;
                }
            }
        }
        i += 1;
    }
    spans
}

fn parse_blocks(units: &[u16], include_trailing_empty: bool) -> (Vec<LineBlock>, Vec<Value>, Vec<Value>) {
    if units.is_empty() {
        return (Vec::new(), Vec::new(), Vec::new());
    }
    let total = units.len();
    let mut blocks = Vec::new();
    let mut inlines = Vec::new();
    let mut decorations = Vec::new();

    let mut in_code_fence = false;
    let mut fence_char = 0x60u16;
    let mut fence_len = 0usize;
    let mut code_block_start: Option<usize> = None;
    let mut quote_start: Option<usize> = None;
    let mut quote_end = 0usize;

    let flush_quote = |quote_start: &mut Option<usize>, quote_end: &mut usize, decorations: &mut Vec<Value>| {
        if let Some(start) = *quote_start
            && *quote_end > start
        {
            decorations.push(json!({
                "kind": "blockquote",
                "start": start,
                "end": *quote_end,
            }));
        }
        *quote_start = None;
        *quote_end = 0;
    };

    let mut pos = 0usize;
    while pos <= total {
        let nl = units[pos..].iter().position(|&c| c == 0x0A).map(|o| pos + o);
        let content_end = nl.unwrap_or(total);
        let full_end = nl.map_or(total, |n| n + 1);
        let line = &units[pos..content_end];

        if in_code_fence {
            if is_closing_fence(line, fence_char, fence_len) {
                blocks.push(LineBlock {
                    start: pos,
                    content_end,
                    full_end,
                    kind: LineKind::CodeFence {
                        opening: false,
                        language: None,
                    },
                });
                if let Some(start) = code_block_start.take() {
                    decorations.push(json!({
                        "kind": "codeBlock",
                        "start": start,
                        "end": content_end.max(start + 1),
                    }));
                }
                in_code_fence = false;
            } else {
                blocks.push(LineBlock {
                    start: pos,
                    content_end,
                    full_end,
                    kind: LineKind::CodeLine,
                });
            }
        } else if let Some((ch, len, lang)) = parse_opening_fence(line) {
            flush_quote(&mut quote_start, &mut quote_end, &mut decorations);
            in_code_fence = true;
            fence_char = ch;
            fence_len = len;
            code_block_start = Some(pos);
            blocks.push(LineBlock {
                start: pos,
                content_end,
                full_end,
                kind: LineKind::CodeFence {
                    opening: true,
                    language: if lang.is_empty() { None } else { Some(lang) },
                },
            });
        } else {
            let kind = classify_line(line, pos);
            match &kind {
                LineKind::Blockquote { .. } => {
                    if quote_start.is_none() {
                        quote_start = Some(pos);
                    }
                    quote_end = content_end.max(pos + 1);
                }
                LineKind::HorizontalRule => {
                    flush_quote(&mut quote_start, &mut quote_end, &mut decorations);
                    decorations.push(json!({
                        "kind": "horizontalRule",
                        "start": pos,
                        "end": content_end,
                    }));
                }
                _ => flush_quote(&mut quote_start, &mut quote_end, &mut decorations),
            }
            let inline_start = match &kind {
                LineKind::Heading { marker_end, .. }
                | LineKind::Blockquote { marker_end, .. }
                | LineKind::BulletList { marker_end, .. }
                | LineKind::OrderedList { marker_end, .. }
                | LineKind::TaskList { marker_end, .. } => *marker_end,
                LineKind::HorizontalRule | LineKind::CodeFence { .. } | LineKind::CodeLine => {
                    content_end
                }
                LineKind::Paragraph | LineKind::TableRow => pos,
            };
            blocks.push(LineBlock {
                start: pos,
                content_end,
                full_end,
                kind,
            });
            if inline_start < content_end {
                inlines.extend(parse_inlines(units, inline_start, content_end));
            }
        }

        if nl.is_none() {
            break;
        }
        if !include_trailing_empty && full_end == total {
            break;
        }
        pos = full_end;
    }

    if in_code_fence
        && let Some(start) = code_block_start
    {
        decorations.push(json!({
            "kind": "codeBlock",
            "start": start,
            "end": total.max(start + 1),
        }));
    }
    flush_quote(&mut quote_start, &mut quote_end, &mut decorations);
    (blocks, inlines, decorations)
}

fn block_to_json(block: &LineBlock) -> Value {
    match &block.kind {
        LineKind::Paragraph => json!({
            "start": block.start, "contentEnd": block.content_end, "fullEnd": block.full_end,
            "kind": "paragraph",
        }),
        LineKind::Heading {
            level,
            marker_start,
            marker_end,
        } => json!({
            "start": block.start, "contentEnd": block.content_end, "fullEnd": block.full_end,
            "kind": "heading", "level": level, "markerStart": marker_start, "markerEnd": marker_end,
        }),
        LineKind::Blockquote {
            marker_start,
            marker_end,
            depth,
        } => json!({
            "start": block.start, "contentEnd": block.content_end, "fullEnd": block.full_end,
            "kind": "blockquote", "markerStart": marker_start, "markerEnd": marker_end, "depth": depth,
        }),
        LineKind::BulletList {
            marker_start,
            marker_end,
            indent,
        } => json!({
            "start": block.start, "contentEnd": block.content_end, "fullEnd": block.full_end,
            "kind": "bulletList", "markerStart": marker_start, "markerEnd": marker_end, "indent": indent,
        }),
        LineKind::OrderedList {
            marker_start,
            marker_end,
            indent,
        } => json!({
            "start": block.start, "contentEnd": block.content_end, "fullEnd": block.full_end,
            "kind": "orderedList", "markerStart": marker_start, "markerEnd": marker_end, "indent": indent,
        }),
        LineKind::TaskList {
            marker_start,
            marker_end,
            checkbox_start,
            checkbox_end,
            checked,
            indent,
        } => json!({
            "start": block.start, "contentEnd": block.content_end, "fullEnd": block.full_end,
            "kind": "taskList", "markerStart": marker_start, "markerEnd": marker_end,
            "checkboxStart": checkbox_start, "checkboxEnd": checkbox_end,
            "checked": checked, "indent": indent,
        }),
        LineKind::CodeFence { opening, language } => json!({
            "start": block.start, "contentEnd": block.content_end, "fullEnd": block.full_end,
            "kind": "codeFence", "opening": opening, "language": language,
        }),
        LineKind::CodeLine => json!({
            "start": block.start, "contentEnd": block.content_end, "fullEnd": block.full_end,
            "kind": "codeLine",
        }),
        LineKind::HorizontalRule => json!({
            "start": block.start, "contentEnd": block.content_end, "fullEnd": block.full_end,
            "kind": "horizontalRule",
        }),
        LineKind::TableRow => json!({
            "start": block.start, "contentEnd": block.content_end, "fullEnd": block.full_end,
            "kind": "tableRow",
        }),
    }
}

pub fn parse(text: &str, include_trailing_empty: bool) -> Value {
    let units = to_utf16(text);
    let (blocks, inlines, decorations) = parse_blocks(&units, include_trailing_empty);
    json!({
        "blocks": blocks.iter().map(block_to_json).collect::<Vec<_>>(),
        "inlines": inlines,
        "decorations": decorations,
    })
}

fn clamp_selection(start: usize, end: usize, len: usize) -> (usize, usize) {
    let s = start.min(end).min(len);
    let e = start.max(end).min(len);
    (s, e)
}

fn expanded_lines_bounds(units: &[u16], start: usize, end: usize) -> (usize, usize) {
    if units.is_empty() {
        return (0, 0);
    }
    let line_start = if start == 0 {
        0
    } else {
        units[..start]
            .iter()
            .rposition(|&c| c == 0x0A)
            .map_or(0, |p| p + 1)
    };
    let probe = if end > start { end - 1 } else { start };
    let line_end = units[probe.min(units.len())..]
        .iter()
        .position(|&c| c == 0x0A)
        .map_or(units.len(), |o| probe.min(units.len()) + o);
    (line_start, line_end)
}

fn toggle_wrap(units: &[u16], s: usize, e: usize, marker: &str) -> (String, usize, usize) {
    let m_units = to_utf16(marker);
    let m_len = m_units.len();
    let sel_len = e - s;
    let selected = &units[s..e];

    if sel_len >= m_len * 2
        && selected.starts_with(&m_units)
        && selected.ends_with(&m_units)
    {
        let inner = from_utf16(&selected[m_len..sel_len - m_len]);
        let inner_len = sel_len - m_len * 2;
        return (replace_utf16(units, s, e, &inner), s, s + inner_len);
    }
    if s >= m_len
        && e + m_len <= units.len()
        && &units[s - m_len..s] == m_units.as_slice()
        && &units[e..e + m_len] == m_units.as_slice()
    {
        let inner = from_utf16(selected);
        return (
            replace_utf16(units, s - m_len, e + m_len, &inner),
            s - m_len,
            s - m_len + sel_len,
        );
    }
    let wrapped = format!("{marker}{}{marker}", from_utf16(selected));
    (
        replace_utf16(units, s, e, &wrapped),
        s + m_len,
        s + m_len + sel_len,
    )
}

fn insert_link(units: &[u16], s: usize, e: usize) -> (String, usize, usize) {
    let selected = from_utf16(&units[s..e]);
    let trimmed = selected.trim();
    if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        let rep = format!("[]({trimmed})");
        return (replace_utf16(units, s, e, &rep), s + 1, s + 1);
    }
    if !selected.is_empty() {
        let placeholder = "https://";
        let rep = format!("[{selected}]({placeholder})");
        let url_start = s + 1 + (e - s) + 2;
        return (
            replace_utf16(units, s, e, &rep),
            url_start,
            url_start + placeholder.len(),
        );
    }
    (replace_utf16(units, s, e, "[](https://)"), s + 1, s + 1)
}

fn strip_heading(line: &str) -> (usize, String) {
    let trimmed = line.trim_start_matches(' ');
    let hashes = trimmed.bytes().take_while(|&b| b == b'#').count();
    if (1..=6).contains(&hashes) {
        let rest = &trimmed[hashes..];
        if let Some(after) = rest.strip_prefix(' ').or_else(|| rest.strip_prefix('\t')) {
            return (hashes, after.to_string());
        }
    }
    (0, line.to_string())
}

fn apply_heading(units: &[u16], s: usize, e: usize, level: usize) -> (String, usize, usize) {
    let level = level.min(6);
    let (ls, le) = expanded_lines_bounds(units, s, e);
    let block = from_utf16(&units[ls..le]);
    let lines: Vec<&str> = block.split('\n').collect();
    let all_same = level > 0 && lines.iter().all(|l| strip_heading(l).0 == level);
    let prefix = if all_same || level == 0 {
        String::new()
    } else {
        format!("{} ", "#".repeat(level))
    };
    let transformed: String = lines
        .iter()
        .map(|l| format!("{prefix}{}", strip_heading(l).1))
        .collect::<Vec<_>>()
        .join("\n");
    let new_len = transformed.encode_utf16().count();
    let updated = replace_utf16(units, ls, le, &transformed);
    if s == e {
        (updated, ls + new_len, ls + new_len)
    } else {
        (updated, ls, ls + new_len)
    }
}

fn toggle_line_prefix(units: &[u16], s: usize, e: usize, prefix: &str) -> (String, usize, usize) {
    let (ls, le) = expanded_lines_bounds(units, s, e);
    let block = from_utf16(&units[ls..le]);
    let lines: Vec<&str> = block.split('\n').collect();
    let all_have = lines.iter().any(|l| l.starts_with(prefix))
        && lines
            .iter()
            .all(|l| l.trim().is_empty() || l.starts_with(prefix));
    let transformed: String = lines
        .iter()
        .map(|l| {
            if all_have {
                l.strip_prefix(prefix).unwrap_or(l).to_string()
            } else {
                format!("{prefix}{l}")
            }
        })
        .collect::<Vec<_>>()
        .join("\n");
    let new_len = transformed.encode_utf16().count();
    let updated = replace_utf16(units, ls, le, &transformed);
    if s == e {
        (updated, ls + new_len, ls + new_len)
    } else {
        (updated, ls, ls + new_len)
    }
}

fn strip_ordered(line: &str) -> Option<&str> {
    let digits = line.bytes().take_while(|b| b.is_ascii_digit()).count();
    if digits == 0 {
        return None;
    }
    line[digits..].strip_prefix(". ")
}

fn toggle_ordered_list(units: &[u16], s: usize, e: usize) -> (String, usize, usize) {
    let (ls, le) = expanded_lines_bounds(units, s, e);
    let block = from_utf16(&units[ls..le]);
    let lines: Vec<&str> = block.split('\n').collect();
    let all_ordered = lines.iter().all(|l| strip_ordered(l).is_some());
    let mut counter = 1usize;
    let transformed: String = lines
        .iter()
        .map(|l| {
            if all_ordered && let Some(stripped) = strip_ordered(l) {
                return stripped.to_string();
            }
            let out = format!("{counter}. {}", strip_ordered(l).unwrap_or(l));
            counter += 1;
            out
        })
        .collect::<Vec<_>>()
        .join("\n");
    let new_len = transformed.encode_utf16().count();
    let updated = replace_utf16(units, ls, le, &transformed);
    if s == e {
        (updated, ls + new_len, ls + new_len)
    } else {
        (updated, ls, ls + new_len)
    }
}

fn apply_code_block(units: &[u16], s: usize, e: usize) -> (String, usize, usize) {
    let selected = from_utf16(&units[s..e]);
    let leading = if s > 0 && units[s - 1] != 0x0A { "\n" } else { "" };
    let prefix = format!("{leading}```\n");
    let rep = format!("{prefix}{selected}\n```");
    let updated = replace_utf16(units, s, e, &rep);
    let content_start = s + prefix.encode_utf16().count();
    (updated, content_start, content_start + (e - s))
}

fn insert_horizontal_rule(units: &[u16], s: usize, e: usize) -> (String, usize, usize) {
    let leading = if s > 0 && units[s - 1] != 0x0A {
        "\n\n"
    } else {
        ""
    };
    let rep = format!("{leading}---\n\n");
    let rep_len = rep.encode_utf16().count();
    let updated = replace_utf16(units, s, e, &rep);
    (updated, s + rep_len, s + rep_len)
}

pub fn toggle_task_at_offset(text: &str, offset: usize) -> Option<(String, usize, usize)> {
    let units = to_utf16(text);
    if offset > units.len() {
        return None;
    }
    let (blocks, _, _) = parse_blocks(&units, true);
    let block = blocks
        .iter()
        .find(|b| offset >= b.start && offset <= b.content_end)?;
    let LineKind::TaskList {
        checkbox_start,
        checkbox_end,
        checked,
        ..
    } = block.kind
    else {
        return None;
    };
    let replacement = if checked { "[ ]" } else { "[x]" };
    let updated = replace_utf16(&units, checkbox_start, checkbox_end, replacement);
    let new_offset = offset.min(updated.encode_utf16().count());
    Some((updated, new_offset, new_offset))
}

pub fn handle_newline(text: &str, sel_start: usize, sel_end: usize) -> Option<(String, usize, usize)> {
    let units = to_utf16(text);
    let (s, e) = clamp_selection(sel_start, sel_end, units.len());
    if s != e {
        return None;
    }
    let (blocks, _, _) = parse_blocks(&units, true);
    if let Some(block) = blocks.iter().find(|b| s >= b.start && s <= b.content_end)
        && matches!(block.kind, LineKind::CodeLine | LineKind::CodeFence { .. })
    {
        return None;
    }
    let (line_start, line_end) = expanded_lines_bounds(&units, s, s);
    let line = from_utf16(&units[line_start..line_end]);
    let cursor_in_line = s - line_start;
    let indent: String = line.chars().take_while(|&c| c == ' ' || c == '\t').collect();
    let indent_u16 = indent.encode_utf16().count();
    let rest = &line[indent.len()..];

    for bullet in ["- ", "* ", "+ "] {
        for box_str in ["[ ] ", "[x] ", "[X] "] {
            let prefix = format!("{bullet}{box_str}");
            if let Some(body) = rest.strip_prefix(&prefix) {
                let prefix_u16 = indent_u16 + prefix.encode_utf16().count();
                if cursor_in_line < prefix_u16 {
                    return None;
                }
                if body.trim().is_empty() {
                    return Some((replace_utf16(&units, line_start, line_end, ""), line_start, line_start));
                }
                let ins = format!("\n{indent}{bullet}[ ] ");
                let caret = s + ins.encode_utf16().count();
                return Some((replace_utf16(&units, s, s, &ins), caret, caret));
            }
        }
        if let Some(body) = rest.strip_prefix(bullet) {
            let prefix_u16 = indent_u16 + bullet.encode_utf16().count();
            if cursor_in_line < prefix_u16 {
                return None;
            }
            if body.trim().is_empty() {
                return Some((replace_utf16(&units, line_start, line_end, ""), line_start, line_start));
            }
            let ins = format!("\n{indent}{bullet}");
            let caret = s + ins.encode_utf16().count();
            return Some((replace_utf16(&units, s, s, &ins), caret, caret));
        }
    }

    let digit_bytes = rest.bytes().take_while(|b| b.is_ascii_digit()).count();
    if (1..=8).contains(&digit_bytes)
        && let Ok(num) = rest[..digit_bytes].parse::<i64>()
    {
        let tail = &rest[digit_bytes..];
        if let Some(first_punct) = tail.chars().next()
            && (first_punct == '.' || first_punct == ')')
            && tail[1..].starts_with(' ')
        {
            let prefix_u16 = indent_u16 + digit_bytes + 2;
            if cursor_in_line < prefix_u16 {
                return None;
            }
            let body = &tail[2..];
            if body.trim().is_empty() {
                return Some((replace_utf16(&units, line_start, line_end, ""), line_start, line_start));
            }
            let ins = format!("\n{indent}{}{first_punct} ", num + 1);
            let caret = s + ins.encode_utf16().count();
            return Some((replace_utf16(&units, s, s, &ins), caret, caret));
        }
    }

    if rest.starts_with('>') {
        let prefix = if rest.starts_with("> ") { "> " } else { ">" };
        let prefix_u16 = indent_u16 + prefix.len();
        if cursor_in_line < prefix_u16 {
            return None;
        }
        let body = &rest[prefix.len()..];
        if body.trim().is_empty() {
            return Some((replace_utf16(&units, line_start, line_end, ""), line_start, line_start));
        }
        let ins = format!("\n{indent}> ");
        let caret = s + ins.encode_utf16().count();
        return Some((replace_utf16(&units, s, s, &ins), caret, caret));
    }

    None
}

pub fn handle_indent(
    text: &str,
    sel_start: usize,
    sel_end: usize,
    outdent: bool,
) -> Option<(String, usize, usize)> {
    let units = to_utf16(text);
    let (s, e) = clamp_selection(sel_start, sel_end, units.len());
    let (ls, le) = expanded_lines_bounds(&units, s, e);
    let block = from_utf16(&units[ls..le]);
    let lines: Vec<&str> = block.split('\n').collect();

    let mut changed = false;
    let mut delta_first = 0isize;
    let mut total_delta = 0isize;
    let mut new_lines = Vec::with_capacity(lines.len());

    for (idx, line) in lines.iter().enumerate() {
        if outdent {
            if let Some(stripped) = line.strip_prefix("  ") {
                new_lines.push(stripped.to_string());
                changed = true;
                if idx == 0 {
                    delta_first = -2;
                }
                total_delta -= 2;
            } else if let Some(stripped) = line.strip_prefix('\t').or_else(|| line.strip_prefix(' ')) {
                new_lines.push(stripped.to_string());
                changed = true;
                if idx == 0 {
                    delta_first = -1;
                }
                total_delta -= 1;
            } else {
                new_lines.push((*line).to_string());
            }
        } else {
            new_lines.push(format!("  {line}"));
            changed = true;
            if idx == 0 {
                delta_first = 2;
            }
            total_delta += 2;
        }
    }
    if !changed {
        return None;
    }
    let replacement = new_lines.join("\n");
    let updated = replace_utf16(&units, ls, le, &replacement);
    let updated_len = updated.encode_utf16().count();
    let new_loc = ((s as isize + delta_first).max(ls as isize) as usize).min(updated_len);
    let sel_len = e - s;
    let new_len = ((sel_len as isize + (total_delta - delta_first)).max(0) as usize)
        .min(updated_len - new_loc);
    Some((updated, new_loc, new_loc + new_len))
}

pub fn apply_action(
    text: &str,
    sel_start: usize,
    sel_end: usize,
    action: &str,
    level: Option<usize>,
    offset: Option<usize>,
) -> Result<(String, usize, usize)> {
    let units = to_utf16(text);
    let (s, e) = clamp_selection(sel_start, sel_end, units.len());
    let res = match action {
        "bold" => toggle_wrap(&units, s, e, "**"),
        "italic" => toggle_wrap(&units, s, e, "*"),
        "strikethrough" => toggle_wrap(&units, s, e, "~~"),
        "inlineCode" => toggle_wrap(&units, s, e, "`"),
        "highlight" => toggle_wrap(&units, s, e, "=="),
        "link" => insert_link(&units, s, e),
        "heading" => apply_heading(&units, s, e, level.unwrap_or(0)),
        "blockquote" => toggle_line_prefix(&units, s, e, "> "),
        "bulletList" => toggle_line_prefix(&units, s, e, "- "),
        "taskList" => toggle_line_prefix(&units, s, e, "- [ ] "),
        "orderedList" => toggle_ordered_list(&units, s, e),
        "codeBlock" => apply_code_block(&units, s, e),
        "horizontalRule" => insert_horizontal_rule(&units, s, e),
        "toggleTask" => {
            let off = offset.unwrap_or(s);
            toggle_task_at_offset(text, off).unwrap_or_else(|| (text.to_string(), s, e))
        }
        other => bail!("unknown markdown action: {other}"),
    };
    Ok(res)
}

pub fn dispatch(method: &str, input: &Value) -> Result<Option<Value>> {
    let value = match method {
        "md_stats" => stats(input["text"].as_str().context("missing text")?),
        "md_parse" => parse(
            input["text"].as_str().context("missing text")?,
            input["includeTrailingEmpty"].as_bool().unwrap_or(false),
        ),
        "md_apply" => {
            let text = input["text"].as_str().context("missing text")?;
            let sel_start = input["selectionStart"].as_u64().unwrap_or(0) as usize;
            let sel_end = input["selectionEnd"].as_u64().unwrap_or(sel_start as u64) as usize;
            let action = input["action"].as_str().context("missing action")?;
            let level = input["level"].as_u64().map(|v| v as usize);
            let offset = input["offset"].as_u64().map(|v| v as usize);
            let (updated, start, end) = apply_action(text, sel_start, sel_end, action, level, offset)?;
            json!({ "text": updated, "selectionStart": start, "selectionEnd": end })
        }
        "md_handle_newline" => {
            let text = input["text"].as_str().context("missing text")?;
            let sel_start = input["selectionStart"].as_u64().unwrap_or(0) as usize;
            let sel_end = input["selectionEnd"].as_u64().unwrap_or(sel_start as u64) as usize;
            match handle_newline(text, sel_start, sel_end) {
                Some((updated, start, end)) => json!({
                    "handled": true, "text": updated, "selectionStart": start, "selectionEnd": end,
                }),
                None => json!({ "handled": false }),
            }
        }
        "md_handle_indent" => {
            let text = input["text"].as_str().context("missing text")?;
            let sel_start = input["selectionStart"].as_u64().unwrap_or(0) as usize;
            let sel_end = input["selectionEnd"].as_u64().unwrap_or(sel_start as u64) as usize;
            let outdent = input["outdent"].as_bool().unwrap_or(false);
            match handle_indent(text, sel_start, sel_end, outdent) {
                Some((updated, start, end)) => json!({
                    "handled": true, "text": updated, "selectionStart": start, "selectionEnd": end,
                }),
                None => json!({ "handled": false }),
            }
        }
        "md_toggle_task" => {
            let text = input["text"].as_str().context("missing text")?;
            let offset = input["offset"].as_u64().context("missing offset")? as usize;
            match toggle_task_at_offset(text, offset) {
                Some((updated, start, end)) => json!({
                    "handled": true, "text": updated, "selectionStart": start, "selectionEnd": end,
                }),
                None => json!({ "handled": false }),
            }
        }
        _ => return Ok(None),
    };
    Ok(Some(value))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_headings_tasks_code_fences_and_inlines_with_utf16_ranges() {
        let doc = "# 你好 **world**\n- [ ] task\n```rust\nfn main() {}\n```";
        let parsed = parse(doc, false);
        let blocks = parsed["blocks"].as_array().unwrap();
        assert_eq!(blocks.len(), 5);
        assert_eq!(blocks[0]["kind"], "heading");
        assert_eq!(blocks[0]["level"], 1);
        assert_eq!(blocks[1]["kind"], "taskList");
        assert_eq!(blocks[1]["checked"], false);
        assert_eq!(blocks[2]["kind"], "codeFence");
        assert_eq!(blocks[2]["language"], "rust");
        let inlines = parsed["inlines"].as_array().unwrap();
        assert_eq!(inlines.len(), 1);
        assert_eq!(inlines[0]["kind"], "bold");
        assert_eq!(inlines[0]["fullStart"], 5);
        assert_eq!(inlines[0]["fullEnd"], 14);
    }

    #[test]
    fn smart_newline_and_toggle_task_work() {
        let (next, s, e) = handle_newline("- [x] done", 10, 10).unwrap();
        assert_eq!(next, "- [x] done\n- [ ] ");
        assert_eq!((s, e), (17, 17));
        let (toggled, _, _) = toggle_task_at_offset("- [ ] todo", 3).unwrap();
        assert_eq!(toggled, "- [x] todo");
    }

    #[test]
    fn stats_counts_cjk_and_latin_words() {
        let s = stats("你好 world\nhello_bar");
        assert_eq!(s["words"], 4);
        assert_eq!(s["lines"], 2);
    }
}
