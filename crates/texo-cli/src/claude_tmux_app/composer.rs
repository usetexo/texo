//! Input safety uses cells and the live cursor, never suggestion wording.
use super::*;

#[derive(Debug)]
struct Cell {
    ch: char,
    dim: bool,
    inverse: bool,
}

pub(super) struct Snapshot {
    pub plain: String,
    rows: Vec<Vec<Cell>>,
    cursor: (usize, usize),
}

impl Snapshot {
    fn parse(capture: &str) -> Option<Self> {
        let (ansi, cursor) = capture.trim_end_matches('\n').rsplit_once('\n')?;
        let (x, y) = cursor.split_once(',')?;
        let cursor = (x.parse().ok()?, y.parse().ok()?);
        let mut rows = vec![Vec::new()];
        let (mut dim, mut inverse) = (false, false);
        let mut chars = ansi.chars().peekable();
        let mut plain = String::new();
        while let Some(ch) = chars.next() {
            if ch == '\x1b' {
                match chars.next()? {
                    '[' => {
                        let mut sgr = String::new();
                        loop {
                            let c = chars.next()?;
                            if c == 'm' {
                                break;
                            }
                            if !c.is_ascii_digit() && c != ';' {
                                return None;
                            }
                            sgr.push(c);
                        }
                        let codes: Vec<u16> = sgr
                            .split(';')
                            .map(|s| if s.is_empty() { Ok(0) } else { s.parse() })
                            .collect::<std::result::Result<_, _>>()
                            .ok()?;
                        let mut i = 0;
                        while i < codes.len() {
                            match codes[i] {
                                0 => {
                                    dim = false;
                                    inverse = false;
                                }
                                2 => dim = true,
                                7 => inverse = true,
                                22 => dim = false,
                                27 => inverse = false,
                                // RGB/palette channel values are not SGR attributes.
                                38 | 48 | 58 => {
                                    i += match codes.get(i + 1)? {
                                        5 => 2,
                                        2 => 4,
                                        _ => return None,
                                    };
                                    codes.get(i)?;
                                }
                                _ => {}
                            }
                            i += 1;
                        }
                    }
                    ']' => loop {
                        match chars.next()? {
                            '\x07' => break,
                            '\x1b' if chars.next()? == '\\' => break,
                            _ => {}
                        }
                    },
                    _ => return None,
                }
            } else {
                plain.push(ch);
                if ch == '\n' {
                    rows.push(Vec::new());
                } else if ch.is_control() {
                    return None;
                } else {
                    rows.last_mut()?.push(Cell { ch, dim, inverse });
                }
            }
        }
        Some(Self {
            plain,
            rows,
            cursor,
        })
    }

    pub fn cursor_at_home(&self) -> bool {
        let (x, y) = self.cursor;
        let Some(row) = self.rows.get(y) else {
            return false;
        };
        x == 2
            && row.first().is_some_and(|c| c.ch == '❯')
            && row.get(1).is_none_or(|c| c.ch.is_whitespace())
    }

    pub fn empty(&self) -> bool {
        let (x, y) = self.cursor;
        let Some(row) = self.rows.get(y) else {
            return false;
        };
        // Claude's live input starts at column 2. Cursor position alone cannot
        // distinguish a suggestion from a real draft moved to Home.
        if x != 2
            || row.first().is_none_or(|c| c.ch != '❯')
            || row.get(1).is_some_and(|c| !c.ch.is_whitespace())
            || y == 0
            || !is_rule(&self.plain.lines().nth(y - 1).unwrap_or_default())
        {
            return false;
        }
        let mut input = Vec::new();
        let mut end = None;
        for (i, row) in self.rows.iter().enumerate().skip(y) {
            let text: String = row.iter().map(|c| c.ch).collect();
            if i > y && is_rule(&text) {
                end = Some(i);
                break;
            }
            input.extend(row.iter().skip(if i == y { 2 } else { 0 }));
        }
        let Some(end) = end else {
            return false;
        };
        // State belongs to the UI around the composer. Hint/draft words such
        // as "1. ..." or "esc to interrupt" must not masquerade as its footer.
        // Collapse continuation rows here, while checking every cell below.
        let lines: Vec<_> = self.plain.lines().collect();
        let context = lines[..y]
            .iter()
            .copied()
            .chain(["❯ "])
            .chain(lines[end..].iter().copied())
            .collect::<Vec<_>>()
            .join("\n");
        if terminal::state(&context) != terminal::State::Idle {
            return false;
        }
        let visible: Vec<_> = input
            .iter()
            .enumerate()
            .filter(|(_, c)| !c.ch.is_whitespace())
            .collect();
        if visible.is_empty() {
            return true;
        }
        // The software cursor replaces the first hint cell's dim attribute
        // with inverse. Require actual dim text after it, across ALL wraps.
        // A single ambiguous cell or a colourless terminal stays protected.
        visible.iter().any(|(_, c)| c.dim)
            && visible.iter().all(|(i, c)| c.dim || (*i == 0 && c.inverse))
    }
}

impl Pane {
    pub(super) async fn input_snapshot(&self) -> Option<Snapshot> {
        // Both synchronous commands run together in the tmux server queue.
        // Keep plain screen consumers unchanged; only input guards need SGR.
        let capture = self
            .call(&[
                "capture-pane",
                "-p",
                "-e",
                "-t",
                "claude",
                ";",
                "display-message",
                "-p",
                "-t",
                "claude",
                "#{cursor_x},#{cursor_y}",
            ])
            .await
            .ok()?;
        Snapshot::parse(&capture)
    }

    pub(super) async fn empty_composer(&self) -> bool {
        self.input_snapshot().await.is_some_and(|s| s.empty())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn snapshot(input: &str, cursor: &str) -> Snapshot {
        Snapshot::parse(&format!("Non-dim diff outside composer\n────────────────────\n❯ {input}\n────────────────────\n? for shortcuts\n{cursor}\n")).unwrap()
    }

    #[test]
    fn hints_use_attributes_not_language_or_static_words() {
        for hint in [
            "run the tests",
            "检查这次修改",
            "Try \"an example\"",
            "中文 and English\n  wrapped suggestion",
            "8 个计数",
            "1. check this change",
            "esc to interrupt",
        ] {
            assert!(snapshot(&format!("\x1b[2m{hint}\x1b[0m"), "2,2").empty());
            assert!(!snapshot(hint, "2,2").empty(), "real draft at Home: {hint}");
        }
        assert!(snapshot("\x1b[7m检\x1b[0;2m查下一步\x1b[0m", "2,2").empty());
        assert!(snapshot("", "2,2").empty());
        assert!(snapshot("\x1b[7m \x1b[0m", "2,2").empty());
        // capture-pane trims a normal trailing ASCII space on an empty row.
        assert!(
            Snapshot::parse(
                "────────────────────\n❯\n────────────────────\n? for shortcuts\n2,1\n"
            )
            .unwrap()
            .empty()
        );
    }

    #[test]
    fn protects_whole_draft_focus_and_unknown_attributes() {
        for input in [
            "\x1b[7mR\x1b[0meal draft",
            "\x1b[7m字\x1b[0m",
            "\n  second-line draft",
            "\x1b[2mhint\x1b[0m\n  real draft",
            "\x1b[38;2;2;7;22mcoloured draft\x1b[0m",
            "[Pasted text #1 +20 lines]",
        ] {
            assert!(!snapshot(input, "2,2").empty(), "{input:?}");
        }
        for cursor in ["3,2", "2,0", "2,3", "200,200"] {
            assert!(!snapshot("\x1b[2msuggestion\x1b[0m", cursor).empty());
        }
        assert!(!snapshot("\x1b[2mhint\x1b[0m", "2,2").plain.is_empty());
        assert!(Snapshot::parse("broken capture").is_none());
        assert!(Snapshot::parse("\x1b[2J\n2,0\n").is_none());
        let menu = "────────────────────\n❯ \x1b[2mhint\x1b[0m\n────────────────────\n❯ 1. Yes\n  2. No\nEnter to confirm · Esc to cancel\n2,1\n";
        assert!(!Snapshot::parse(menu).unwrap().empty());
    }

    #[test]
    fn real_tmux_sgr_wraps_and_side_content_have_conservative_boundaries() {
        // Minimized real 2.1.318 capture: NBSP, inverse wide cursor cell,
        // reset+dim, palette colours, and an OSC hyperlink outside input.
        let ansi = "\x1b]8;;https://example.invalid\x1b\\Diff outside input\x1b]8;;\x1b\\\n\x1b[38;5;244m────────────────────\n\x1b[39m❯\u{a0}\x1b[7m检\x1b[0;2m查 English\n  wrapped text\x1b[0m\n\x1b[38;5;244m────────────────────\n\x1b[39m? for shortcuts\n2,2\n";
        let screen = Snapshot::parse(ansi).unwrap();
        assert!(screen.empty());
        assert!(!screen.plain.contains('\x1b'));
        // An unknown split layout sharing rows with a diff is not permission
        // to overwrite the input. A normal diff above the border is harmless.
        assert!(
            !Snapshot::parse(&ansi.replace("─\n", "─ │ + diff\n"))
                .unwrap()
                .empty()
        );
        assert!(
            !Snapshot::parse(&ansi.replace("wrapped text", "\x1b[22mreal continuation"))
                .unwrap()
                .empty()
        );
    }
}
