//!
//!
//!
//!
//!
//!
//!

use anyhow::{Context, Result};
use libghostty_vt::render::RenderState;
use libghostty_vt::screen::CellWide;
use libghostty_vt::style::{RgbColor, Style};
use libghostty_vt::terminal::{Mode, Options, ScrollViewport, Terminal};

use crate::screen::ScreenState;

const MAX_SCROLLBACK: usize = 10_000;

///
///
const MAX_HISTORY_BYTES: usize = 1 << 20;

///
const MODES: &[(Mode, &str)] = &[
    (Mode::ALT_SCREEN_SAVE, "1049"),
    (Mode::BRACKETED_PASTE, "2004"),
    (Mode::DECCKM, "1"),
    (Mode::WRAPAROUND, "7"),
    (Mode::SGR_MOUSE, "1006"),
];

const MOUSE_MODES: [u16; 4] = [9, 1000, 1002, 1003];

///
///
///
///
#[derive(Default)]
struct MouseTracker {
    effective: Option<u16>,
    state: CsiState,
}

#[derive(Default)]
enum CsiState {
    #[default]
    Ground,
    Esc,
    Csi { private: bool, params: Vec<u8> },
}

impl MouseTracker {
    fn feed(&mut self, bytes: &[u8]) {
        for &b in bytes {
            self.state = match std::mem::take(&mut self.state) {
                CsiState::Ground => match b {
                    0x1b => CsiState::Esc,
                    _ => CsiState::Ground,
                },
                CsiState::Esc => match b {
                    b'[' => CsiState::Csi { private: false, params: Vec::new() },
                    0x1b => CsiState::Esc,
                    _ => CsiState::Ground,
                },
                CsiState::Csi { private, mut params } => match b {
                    b'?' if !private && params.is_empty() => CsiState::Csi { private: true, params },
                    b'0'..=b'9' | b';' => {
                        params.push(b);
                        CsiState::Csi { private, params }
                    }
                    0x1b => CsiState::Esc,
                    b'h' | b'l' if private => {
                        self.apply(&params, b == b'h');
                        CsiState::Ground
                    }
                    _ => CsiState::Ground,
                },
            };
        }
    }

    fn apply(&mut self, params: &[u8], on: bool) {
        for p in params.split(|&c| c == b';') {
            let Some(n) = std::str::from_utf8(p).ok().and_then(|p| p.parse::<u16>().ok()) else {
                continue;
            };
            if MOUSE_MODES.contains(&n) {
                self.effective = if on { Some(n) } else { None };
            }
        }
    }

    fn restore_bytes(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(48);
        for n in MOUSE_MODES {
            out.extend_from_slice(format!("\x1b[?{n}l").as_bytes());
        }
        if let Some(n) = self.effective {
            out.extend_from_slice(format!("\x1b[?{n}h").as_bytes());
        }
        out
    }
}

pub struct GhosttyScreen {
    terminal: Terminal<'static, 'static>,
    render: RenderState<'static>,
    mouse: MouseTracker,
    answer_queries: bool,
    query_filter: crate::query_filter::QueryFilter,
    replied: std::rc::Rc<std::cell::Cell<bool>>,
    reply_enabled: std::rc::Rc<std::cell::Cell<bool>>,
}

impl GhosttyScreen {
    pub fn new(cols: u16, rows: u16) -> Result<Self> {
        let terminal = Terminal::new(Options {
            cols: cols.max(1),
            rows: rows.max(1),
            max_scrollback: MAX_SCROLLBACK,
        })
        .context("Failed to create libghostty-vt Terminal")?;
        let render = RenderState::new().context("Failed to create libghostty-vt RenderState")?;
        Ok(Self { terminal, render, mouse: MouseTracker::default(), answer_queries: false,
            query_filter: crate::query_filter::QueryFilter::default(),
            replied: Default::default(), reply_enabled: std::rc::Rc::new(std::cell::Cell::new(true)), })
    }

    pub(crate) fn answering(cols: u16, rows: u16) -> Result<Self> {
        let mut screen=Self::new(cols,rows)?;
        screen.answer_queries=true;
        Ok(screen)
    }

    fn serialize(&mut self) -> Result<Vec<u8>> {
        let (cols, lines) = self.viewport_lines()?;
        let rows = lines.len();

        let mut out = Vec::with_capacity(cols as usize * rows * 2);

        for (mode, num) in MODES {
            let on = self.terminal.mode(*mode).unwrap_or(false);
            out.extend_from_slice(format!("\x1b[?{num}{}", if on { "h" } else { "l" }).as_bytes());
        }
        out.extend_from_slice(&self.mouse.restore_bytes());

        out.extend_from_slice(b"\x1b[?7l");
        out.extend_from_slice(b"\x1b[H\x1b[0m\x1b[2J");

        for (y, line) in lines.iter().enumerate() {
            if line.is_empty() {
                continue;
            }
            out.extend_from_slice(format!("\x1b[{};1H", y + 1).as_bytes());
            out.extend_from_slice(line);
        }

        out.extend_from_slice(b"\x1b[0m");
        let wrap_on = self.terminal.mode(Mode::WRAPAROUND).unwrap_or(true);
        out.extend_from_slice(if wrap_on { b"\x1b[?7h" } else { b"\x1b[?7l" });

        let cx = self.terminal.cursor_x().unwrap_or(0);
        let cy = self.terminal.cursor_y().unwrap_or(0);
        out.extend_from_slice(format!("\x1b[{};{}H", cy + 1, cx + 1).as_bytes());

        let visible = self.terminal.is_cursor_visible().unwrap_or(true);
        out.extend_from_slice(if visible { b"\x1b[?25h" } else { b"\x1b[?25l" });

        Ok(out)
    }

    ///
    ///
    fn viewport_lines(&mut self) -> Result<(u16, Vec<Vec<u8>>)> {
        let snapshot = self.render.update(&self.terminal)?;
        let cols = snapshot.cols()?;
        let rows = snapshot.rows()?;

        let mut out = Vec::with_capacity(rows as usize);
        let mut row_iter = libghostty_vt::render::RowIterator::new()?;
        let mut cell_iter = libghostty_vt::render::CellIterator::new()?;
        let mut rows_iter = row_iter.update(&snapshot)?;

        while rows_iter.next().is_some() {
            let mut cells = cell_iter.update(&rows_iter)?;

            let mut line = Vec::new();
            let mut current = Style::default();
            let mut text = String::new();
            let mut x = 0u16;
            //
            let mut visible_len = 0usize;

            while cells.next().is_some() && x < cols {
                //
                //
                let wide = cells
                    .raw_cell()
                    .and_then(|cell| cell.wide())
                    .unwrap_or(CellWide::Narrow);
                if matches!(wide, CellWide::SpacerTail | CellWide::SpacerHead) {
                    x += 1;
                    continue;
                }
                let style = cells.style().unwrap_or_default();
                if style != current {
                    line.extend_from_slice(&sgr(&style, &cells));
                    current = style;
                }
                text.clear();
                let blank = if cells.graphemes_utf8(&mut text).is_ok() && !text.is_empty() {
                    line.extend_from_slice(text.as_bytes());
                    text.chars().all(|c| c == ' ')
                } else {
                    line.push(b' ');
                    true
                };
                let painted = cells.bg_color().ok().flatten().is_some();
                if !blank || painted {
                    visible_len = line.len();
                }
                x += 1;
            }

            line.truncate(visible_len);
            if !line.is_empty() {
                line.extend_from_slice(b"\x1b[0m");
            }
            out.push(line);
        }

        Ok((cols, out))
    }

    ///
    ///
    ///
    ///
    ///
    /// # alt screen
    ///
    ///
    fn history(&mut self) -> Result<Vec<u8>> {
        let history_rows = self.terminal.scrollback_rows().unwrap_or(0);
        let rows = self.terminal.rows().unwrap_or(0) as usize;
        if history_rows == 0 || rows == 0 {
            return Ok(Vec::new());
        }

        let mut lines: Vec<Vec<u8>> = Vec::with_capacity(history_rows);
        let mut offset = 0usize;
        while offset < history_rows {
            self.terminal.scroll_viewport(ScrollViewport::Row(offset));
            let (_, page) = self.viewport_lines()?;
            let take = (history_rows - offset).min(rows);
            lines.extend(page.into_iter().take(take));
            offset += rows;
        }
        self.terminal.scroll_viewport(ScrollViewport::Bottom);

        let mut budget = MAX_HISTORY_BYTES;
        let mut keep = 0usize;
        for line in lines.iter().rev() {
            let cost = line.len() + 2; // Include \r\n.
            if cost > budget {
                break;
            }
            budget -= cost;
            keep += 1;
        }
        let lines = &lines[lines.len() - keep..];
        if lines.is_empty() {
            return Ok(Vec::new());
        }

        let mut out = Vec::with_capacity(MAX_HISTORY_BYTES - budget + rows * 2 + 16);
        out.extend_from_slice(b"\x1b[?1049l");
        out.extend_from_slice(b"\x1b[?7l");
        out.extend_from_slice(b"\x1b[H\x1b[0m\x1b[2J");
        for line in lines {
            out.extend_from_slice(line);
            out.extend_from_slice(b"\r\n");
        }
        for _ in 0..rows - 1 {
            out.extend_from_slice(b"\r\n");
        }
        out.extend_from_slice(b"\x1b[0m");
        Ok(out)
    }
}

impl ScreenState for GhosttyScreen {
    fn set_pty_writer(&mut self, writer: Box<dyn Fn(Vec<u8>) + Send>) {
        if self.answer_queries {
            let replied=self.replied.clone(); let enabled=self.reply_enabled.clone();
            self.terminal.on_pty_write(move |_, bytes| {
                if enabled.get() { replied.set(true); writer(bytes.to_vec()); }
            })
                .expect("install native PTY query replies");
        }
    }
    fn feed_for_viewers(&mut self, bytes: Vec<u8>) -> Vec<u8> {
        if !self.answer_queries { self.feed(&bytes); return bytes; }
        let terminal=&mut self.terminal; let mouse=&mut self.mouse;
        let replied=&self.replied; let enabled=&self.reply_enabled;
        self.query_filter.feed(bytes, |part, answer| {
            replied.set(false); enabled.set(answer);
            mouse.feed(part); terminal.vt_write(part);
            replied.get()
        })
    }
    fn capture(&mut self, styled: bool, history: bool) -> Result<(String, (u16, u16))> {
        let mut result = String::new();
        if history {
            result.push_str(&String::from_utf8(self.history()?)?);
        }
        let (_, lines) = self.viewport_lines()?;
        for (i, line) in lines.iter().enumerate() {
            if i > 0 { result.push('\n'); }
            result.push_str(std::str::from_utf8(line)?);
        }
        if !styled {
            // Captures contain only VT serialization generated by this engine.
            // Drop CSI controls, including history's viewport setup sequences.
            let mut plain = String::with_capacity(result.len());
            let mut chars = result.chars();
            while let Some(ch) = chars.next() {
                if ch == '\x1b' {
                    if chars.next() == Some('[') {
                        for ch in chars.by_ref() { if ('@'..='~').contains(&ch) { break; } }
                    }
                } else if ch != '\r' { plain.push(ch); }
            }
            result = plain;
        }
        Ok((result, (self.terminal.cursor_x()?, self.terminal.cursor_y()?)))
    }

    fn bracketed_paste(&self) -> bool { self.terminal.mode(Mode::BRACKETED_PASTE).unwrap_or(false) }
    fn feed(&mut self, bytes: &[u8]) {
        self.mouse.feed(bytes);
        self.terminal.vt_write(bytes);
    }

    fn resize(&mut self, cols: u16, rows: u16) {
        if let Err(e) = self.terminal.resize(cols.max(1), rows.max(1), 0, 0) {
            tracing::warn!("Failed to resize VT to {cols}x{rows}: {e}");
        }
    }

    fn restore_bytes(&mut self) -> Vec<u8> {
        match self.serialize() {
            Ok(bytes) => bytes,
            Err(e) => {
                tracing::error!("Failed to serialize screen state; skipping replay for this attach: {e:#}");
                b"\x1b[0m\x1b[H\x1b[2J".to_vec()
            }
        }
    }

    fn history_bytes(&mut self) -> Vec<u8> {
        match self.history() {
            Ok(bytes) => bytes,
            Err(e) => {
                tracing::error!("Failed to serialize scrollback; omitting history for this attach: {e:#}");
                Vec::new()
            }
        }
    }
}

///
fn sgr(style: &Style, cell: &libghostty_vt::render::CellIteration<'_, '_>) -> Vec<u8> {
    let mut s = String::from("\x1b[0");
    if style.bold {
        s.push_str(";1");
    }
    if style.faint {
        s.push_str(";2");
    }
    if style.italic {
        s.push_str(";3");
    }
    if style.underline != libghostty_vt::style::Underline::None {
        s.push_str(";4");
    }
    if style.blink {
        s.push_str(";5");
    }
    if style.inverse {
        s.push_str(";7");
    }
    if style.invisible {
        s.push_str(";8");
    }
    if style.strikethrough {
        s.push_str(";9");
    }
    if style.overline {
        s.push_str(";53");
    }
    if let Ok(Some(RgbColor { r, g, b })) = cell.fg_color() {
        s.push_str(&format!(";38;2;{r};{g};{b}"));
    }
    if let Ok(Some(RgbColor { r, g, b })) = cell.bg_color() {
        s.push_str(&format!(";48;2;{r};{g};{b}"));
    }
    s.push('m');
    s.into_bytes()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canceled_escape_queries_have_one_owner_reply_and_matching_viewer_state() {
        for prefix in [b"\x1b".as_slice(), b"\x1b[1", b"\x1b("] {
            let bytes = [prefix, b"\x1b[6n", b"visible"].concat();
            for split in 0..=bytes.len() {
                let mut owner = GhosttyScreen::answering(40, 5).unwrap();
                let (tx, replies) = std::sync::mpsc::channel();
                owner.set_pty_writer(Box::new(move |bytes| { let _ = tx.send(bytes); }));
                let mut viewer = GhosttyScreen::answering(40, 5).unwrap();
                let (tx, viewer_replies) = std::sync::mpsc::channel();
                viewer.set_pty_writer(Box::new(move |bytes| { let _ = tx.send(bytes); }));
                for chunk in [&bytes[..split], &bytes[split..]] {
                    viewer.feed(&owner.feed_for_viewers(chunk.to_vec()));
                }
                assert_eq!(replies.try_iter().count(), 1, "prefix {prefix:?}, split {split}");
                assert_eq!(viewer_replies.try_iter().count(), 0);
                let actual = owner.capture(false, false).unwrap();
                assert!(actual.0.contains("visible"));
                assert_eq!(actual, viewer.capture(false, false).unwrap());
            }
        }
    }

    fn screen(cols: u16, rows: u16) -> GhosttyScreen {
        GhosttyScreen::new(cols, rows).unwrap()
    }

    #[test]
    fn plain_text_comes_back_in_the_restore() {
        let mut s = screen(40, 5);
        s.feed(b"hello world");
        let out = String::from_utf8_lossy(&s.restore_bytes()).into_owned();
        assert!(out.contains("hello world"), "还原里应该有原文：{out:?}");
    }

    #[test]
    fn the_restore_puts_the_cursor_where_the_session_left_it() {
        let mut s = screen(40, 5);
        s.feed(b"abc");
        let out = String::from_utf8_lossy(&s.restore_bytes()).into_owned();
        assert!(out.contains("\x1b[1;4H"), "光标定位不对：{out:?}");
    }

    #[test]
    fn modes_the_session_turned_on_are_restored() {
        let mut s = screen(40, 5);
        s.feed(b"\x1b[?2004h"); // Enable bracketed paste.
        s.feed(b"\x1b[?1h"); // Enable application cursor keys.
        let out = String::from_utf8_lossy(&s.restore_bytes()).into_owned();
        assert!(out.contains("\x1b[?2004h"), "bracketed paste 没还原：{out:?}");
        assert!(out.contains("\x1b[?1h"), "app cursor keys 没还原：{out:?}");
    }

    #[test]
    fn modes_the_session_left_off_are_explicitly_turned_off() {
        let mut s = screen(40, 5);
        let out = String::from_utf8_lossy(&s.restore_bytes()).into_owned();
        assert!(out.contains("\x1b[?2004l"), "该显式关掉的模式没关：{out:?}");
    }

    #[test]
    fn a_hidden_cursor_stays_hidden_after_restore() {
        let mut s = screen(40, 5);
        s.feed(b"\x1b[?25l");
        let out = String::from_utf8_lossy(&s.restore_bytes()).into_owned();
        assert!(out.contains("\x1b[?25l"), "光标该是隐藏的：{out:?}");
    }

    #[test]
    fn resizing_reflows_instead_of_replaying_stale_bytes() {
        let mut s = screen(10, 4);
        s.feed(b"0123456789ABCDEFGHIJ");
        s.resize(40, 4);
        let out = String::from_utf8_lossy(&s.restore_bytes()).into_owned();
        assert!(
            out.contains("0123456789ABCDEFGHIJ"),
            "变宽后应该重排成一行：{out:?}"
        );
    }

    #[test]
    fn restoring_twice_gives_the_same_bytes() {
        let mut s = screen(40, 5);
        s.feed(b"stable output\r\nsecond line");
        let first = s.restore_bytes();
        let second = s.restore_bytes();
        assert_eq!(first, second, "序列化有副作用");
    }

    #[test]
    fn short_lines_are_not_padded_out_to_the_full_width() {
        let mut s = screen(200, 40);
        s.feed(b"short");
        let out = s.restore_bytes();
        let runs = String::from_utf8_lossy(&out)
            .split(|c| c != ' ')
            .map(str::len)
            .max()
            .unwrap_or(0);
        assert!(runs < 20, "行尾被空格补满了：最长空格串 {runs}");
    }

    #[test]
    fn blank_rows_emit_nothing_at_all() {
        let mut s = screen(80, 40);
        s.feed(b"only one line");
        let out = String::from_utf8_lossy(&s.restore_bytes()).into_owned();
        assert!(!out.contains("\x1b[40;1H"), "空行也发了定位序列：{out:?}");
        assert!(out.contains("\x1b[1;1H"), "有内容的那行没定位：{out:?}");
    }

    #[test]
    fn a_painted_blank_survives_trimming() {
        let mut s = screen(20, 3);
        s.feed(b"\x1b[41m   \x1b[0m"); // Three spaces on a red background
        let out = s.restore_bytes();
        assert!(
            String::from_utf8_lossy(&out).contains("48;2;"),
            "带背景色的空格被砍掉了"
        );
    }

    #[test]
    fn wide_characters_come_back_without_a_spacer_between_them() {
        let mut s = screen(40, 3);
        s.feed("上一版的备份回退".as_bytes());
        let out = String::from_utf8_lossy(&s.restore_bytes()).into_owned();
        assert!(out.contains("上一版的备份回退"), "宽字符被拆开了：{out:?}");
    }

    #[test]
    fn wide_and_narrow_mixed_on_one_line_keep_their_order() {
        let mut s = screen(40, 3);
        s.feed("被截断的存档没有 _sum 尾巴".as_bytes());
        let out = String::from_utf8_lossy(&s.restore_bytes()).into_owned();
        assert!(
            out.contains("被截断的存档没有 _sum 尾巴"),
            "混排被推开了：{out:?}"
        );
    }

    #[test]
    fn an_emoji_is_not_followed_by_a_stray_space() {
        let mut s = screen(40, 3);
        s.feed("ok 🌿 done".as_bytes());
        let out = String::from_utf8_lossy(&s.restore_bytes()).into_owned();
        assert!(out.contains("ok 🌿 done"), "emoji 后面多了空格：{out:?}");
    }

    #[test]
    fn a_wide_character_that_does_not_fit_moves_to_the_next_row_intact() {
        //
        let mut s = screen(5, 3);
        s.feed("abcd中文".as_bytes());
        let out = String::from_utf8_lossy(&s.restore_bytes()).into_owned();
        assert!(out.contains("abcd"), "首行内容不对：{out:?}");
        assert!(out.contains("\x1b[2;1H中文"), "折行那行被推开了：{out:?}");
    }

    #[test]
    fn replaying_a_restore_reproduces_the_very_same_screen() {
        let mut origin = screen(24, 6);
        origin.feed("上一版的备份回退，在最常见的损坏形态\r\n".as_bytes());
        origin.feed("被截断的存档没有 _sum 尾巴 🌿\r\n".as_bytes());
        origin.feed("\x1b[31m红字\x1b[0m 和 \x1b[44m蓝底\x1b[0m".as_bytes());
        let first = origin.restore_bytes();

        let mut replayed = screen(24, 6);
        replayed.feed(&first);
        assert_eq!(
            String::from_utf8_lossy(&replayed.restore_bytes()),
            String::from_utf8_lossy(&first),
            "重放之后屏幕和原来不一样"
        );
    }

    fn scroll_off(s: &mut GhosttyScreen, count: usize) {
        for i in 1..=count {
            s.feed(format!("line{i}\r\n").as_bytes());
        }
    }

    #[test]
    fn nothing_has_scrolled_off_yet_so_there_is_no_history() {
        let mut s = screen(40, 10);
        s.feed(b"one\r\ntwo\r\n");
        assert!(s.history_bytes().is_empty(), "没滚出去就不该有历史");
    }

    #[test]
    fn lines_that_scrolled_off_come_back_in_the_history() {
        let mut s = screen(40, 5);
        scroll_off(&mut s, 40);
        let out = String::from_utf8_lossy(&s.history_bytes()).into_owned();
        assert!(out.contains("line1"), "最老的那行没在历史里：{out:?}");
        assert!(out.contains("line20"), "中间那行没在历史里");
        assert!(!out.contains("line40"), "屏幕上那行被历史重复了一遍");
    }

    #[test]
    fn replaying_history_then_restore_rebuilds_both_halves() {
        let mut origin = screen(24, 6);
        scroll_off(&mut origin, 50);
        origin.feed(b"prompt$ ");
        let history = origin.history_bytes();
        let restore = origin.restore_bytes();

        let mut client = screen(24, 6);
        client.feed(&history);
        client.feed(&restore);

        assert_eq!(
            String::from_utf8_lossy(&client.restore_bytes()),
            String::from_utf8_lossy(&origin.restore_bytes()),
            "当前那一屏没对上"
        );
        assert_eq!(
            client.terminal.scrollback_rows().unwrap(),
            origin.terminal.scrollback_rows().unwrap(),
            "历史行数没对上"
        );
        let replayed = String::from_utf8_lossy(&client.history_bytes()).into_owned();
        let want = String::from_utf8_lossy(&history).into_owned();
        assert_eq!(replayed, want, "重放出来的历史和原来不一样");
    }

    #[test]
    fn the_line_just_above_the_screen_is_not_lost() {
        let mut origin = screen(24, 6);
        scroll_off(&mut origin, 30);
        let history = origin.history_bytes();
        let restore = origin.restore_bytes();

        let mut client = screen(24, 6);
        client.feed(&history);
        client.feed(&restore);
        let back = String::from_utf8_lossy(&client.history_bytes()).into_owned();
        assert!(back.contains("line24"), "紧挨着屏幕的那行丢了：{back:?}");
        assert!(back.contains("line1"), "最老的那行丢了");
    }

    #[test]
    fn history_does_not_disturb_the_screen_snapshot() {
        let mut s = screen(24, 6);
        scroll_off(&mut s, 30);
        let before = s.restore_bytes();
        let _ = s.history_bytes();
        assert_eq!(before, s.restore_bytes(), "取过历史之后屏幕快照变了");
    }

    #[test]
    fn asking_for_history_twice_gives_the_same_bytes() {
        let mut s = screen(24, 6);
        scroll_off(&mut s, 30);
        assert_eq!(s.history_bytes(), s.history_bytes(), "取历史有副作用");
    }

    #[test]
    fn styles_survive_the_trip_through_history() {
        let mut s = screen(24, 6);
        s.feed(b"\x1b[31mred line\x1b[0m\r\n");
        scroll_off(&mut s, 20);
        let out = String::from_utf8_lossy(&s.history_bytes()).into_owned();
        assert!(out.contains("red line"), "历史里没有那行：{out:?}");
        assert!(out.contains("38;2;"), "历史里的颜色丢了：{out:?}");
    }

    #[test]
    fn wide_characters_in_the_history_are_not_pushed_apart() {
        let mut s = screen(24, 6);
        s.feed("上一版的备份回退\r\n".as_bytes());
        scroll_off(&mut s, 20);
        let out = String::from_utf8_lossy(&s.history_bytes()).into_owned();
        assert!(out.contains("上一版的备份回退"), "历史里的宽字符被拆开了");
    }

    #[test]
    fn a_huge_scrollback_stays_inside_the_frame_budget() {
        let mut s = screen(200, 50);
        for i in 0..12_000 {
            s.feed(format!("\x1b[3{}m{}\x1b[0m {}\r\n", i % 8, "x".repeat(150), i).as_bytes());
        }
        let out = s.history_bytes();
        assert!(out.len() <= MAX_HISTORY_BYTES + 4096, "历史帧超预算：{}", out.len());
        let text = String::from_utf8_lossy(&out);
        assert!(text.contains(" 11949"), "最近的历史被砍掉了");
    }

    #[test]
    fn an_alt_screen_session_reports_no_history() {
        let mut s = screen(24, 6);
        scroll_off(&mut s, 30);
        s.feed(b"\x1b[?1049h");
        assert!(s.history_bytes().is_empty(), "alt screen 不该报历史");
    }

    #[test]
    fn an_empty_screen_still_produces_a_valid_reset() {
        let mut s = screen(20, 3);
        let out = s.restore_bytes();
        assert!(!out.is_empty());
        let text = String::from_utf8_lossy(&out);
        assert!(text.contains("\x1b[2J"), "空屏也该先清屏：{text:?}");
    }

    fn mouse_part(out: &[u8]) -> String {
        let s = String::from_utf8_lossy(out).into_owned();
        let mut hits: Vec<(usize, String)> = Vec::new();
        for n in MOUSE_MODES {
            for hl in ["h", "l"] {
                if let Some(i) = s.find(&format!("\x1b[?{n}{hl}")) {
                    hits.push((i, format!("{n}{hl}")));
                }
            }
        }
        hits.sort();
        hits.into_iter().map(|(_, t)| t).collect::<Vec<_>>().join(" ")
    }

    #[test]
    fn a_mouse_mode_switched_off_by_another_mode_number_stays_off() {
        let mut s = screen(40, 5);
        s.feed(b"\x1b[?1003h\x1b[?1006h\x1b[?1000l\x1b[?1006l");
        assert_eq!(mouse_part(&s.restore_bytes()), "9l 1000l 1002l 1003l");
    }

    #[test]
    fn the_effective_mouse_mode_is_sent_after_all_the_resets() {
        let mut s = screen(40, 5);
        s.feed(b"\x1b[?1000h");
        let out = String::from_utf8_lossy(&s.restore_bytes()).into_owned();
        let h = out.find("\x1b[?1000h").expect("生效的模式没发");
        for n in MOUSE_MODES {
            let l = out.find(&format!("\x1b[?{n}l")).expect("没先关掉");
            assert!(l < h, "{n}l 应该在 1000h 之前：{out:?}");
        }
    }

    #[test]
    fn the_latest_mouse_mode_wins() {
        let mut s = screen(40, 5);
        s.feed(b"\x1b[?1000h\x1b[?1003h");
        assert_eq!(mouse_part(&s.restore_bytes()), "9l 1000l 1002l 1003l 1003h");
    }

    #[test]
    fn a_mouse_mode_sequence_split_across_feeds_is_still_tracked() {
        let mut s = screen(40, 5);
        s.feed(b"\x1b[?10");
        s.feed(b"03h");
        assert_eq!(mouse_part(&s.restore_bytes()), "9l 1000l 1002l 1003l 1003h");
    }

    #[test]
    fn mouse_modes_in_one_multi_param_sequence_are_all_applied() {
        let mut s = screen(40, 5);
        s.feed(b"\x1b[?1000;1002;1003h");
        assert_eq!(mouse_part(&s.restore_bytes()), "9l 1000l 1002l 1003l 1003h");
        s.feed(b"\x1b[?1006;1003;1002;1000l");
        assert_eq!(mouse_part(&s.restore_bytes()), "9l 1000l 1002l 1003l");
    }

    #[test]
    fn a_non_private_csi_with_a_mouse_number_is_ignored() {
        let mut s = screen(40, 5);
        s.feed(b"\x1b[1003h\x1b[?1003m\x1b[?1003;5H");
        assert_eq!(mouse_part(&s.restore_bytes()), "9l 1000l 1002l 1003l");
    }
}
