//! Decode PTY program status (OSC 7501), shell command boundaries (OSC 133), titles and
//! progress reports (OSC 9;4). Host-owned OSC 7501/7502/7503 are consumed. Other controls
//! reach attached terminals.

use texo_proto::model::sanitize_title;
use texo_proto::model::{ProgressState, TerminalProgress};

const MAX_PENDING: usize = 4096;

/// Escaped fields come from the shell's preexec hook, never from terminal echo.
fn parse_command(bytes: &[u8]) -> Option<texo_proto::model::ShellCommand> {
    fn unescape(input: &str) -> Option<String> {
        let mut result = Vec::with_capacity(input.len());
        let mut bytes = input.bytes();
        while let Some(byte) = bytes.next() {
            if byte != b'\\' { result.push(byte); continue; }
            match bytes.next()? {
                b'\\' => result.push(b'\\'),
                b'x' => {
                    let a = (bytes.next()? as char).to_digit(16)?;
                    let b = (bytes.next()? as char).to_digit(16)?;
                    result.push((a * 16 + b) as u8);
                }
                _ => return None,
            }
        }
        String::from_utf8(result).ok()
    }
    let input = std::str::from_utf8(bytes).ok()?;
    let (command, cwd) = input.split_once(';')?;
    let record = texo_proto::model::ShellCommand {
        command: unescape(command)?, cwd: unescape(cwd)?.into(),
        started_at: texo_proto::now_millis() / 1000,
    };
    record.valid().then_some(record)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ShellEvent {
    Program {
        records: Vec<texo_proto::program_status::ProgramRecord>,
        state: texo_proto::SessionState,
        active: bool,
        root_idle: bool,
    },
    PasteAcknowledged { nonce: String, accepted: bool },
    Command(texo_proto::model::ShellCommand),
    CommandStarted,
    CommandFinished {
        code: Option<i32>,
    },
    ///
    TitleChanged(String),
    ///
    Progress(Option<TerminalProgress>),
}

#[derive(Default)]
pub struct TerminalScanner {
    buffer: Vec<u8>,
    mode: Mode,
    records: crate::program_status::Records,
    owns_state: bool,
    reported_program: bool,

    progress: Option<TerminalProgress>,
}

#[derive(Default, PartialEq)]
enum Mode {
    #[default]
    Ground,
    Escape,
    Osc,
    String,
    StringEscape,
    OversizeOsc,
    OversizeEscape,
    Discard,
    DiscardEscape,
}

impl TerminalScanner {
    #[cfg(test)]
    pub fn feed(&mut self, bytes: &[u8]) -> Vec<ShellEvent> {
        let mut events = Vec::new();
        self.process(bytes, &mut Vec::new(), |e| events.push(e), || {});
        events
    }

    /// Consume host-owned status, command and editor-receipt sequences before broadcast.
    /// All other output, including other string controls, passes through unchanged.
    pub fn process(
        &mut self,
        bytes: &[u8],
        output: &mut Vec<u8>,
        mut emit: impl FnMut(ShellEvent),
        mut reply: impl FnMut(),
    ) {
        use Mode::*;
        // Collapse adjacent updates in one PTY read before cloning the record set.
        // A root idle transition also signals input readiness, so publish it immediately.
        let mut pending_program = false;
        for &c in bytes {
            match self.mode {
                Ground if c == 0x1b => self.mode = Escape,
                Ground => output.push(c),
                Escape if c == b']' => {
                    self.mode = Osc;
                    self.buffer.clear();
                }
                Escape if c == 0x1b => output.push(c),
                Escape => {
                    output.extend([0x1b, c]);
                    self.mode = if matches!(c, b'P' | b'X' | b'^' | b'_') {
                        String
                    } else {
                        Ground
                    };
                    if c == b'c' && self.progress.take().is_some() {
                        emit(ShellEvent::Progress(None));
                    }
                    if c == b'c' && (pending_program || self.records.active()) {
                        pending_program = false;
                        self.records.reset();
                        self.owns_state = false;
                        emit(ShellEvent::Program {
                            records: vec![],
                            state: Default::default(),
                            active: false,
                            root_idle: false,
                        });
                    }
                }
                Osc => {
                    self.buffer.push(c);
                    if matches!(c, 0x18 | 0x1a) {
                        if !self.buffer.starts_with(b"7501;") && !self.buffer.starts_with(b"7502;") && !self.buffer.starts_with(b"7503;") {
                            output.extend(b"\x1b]");
                            output.extend(&self.buffer);
                        }
                        self.mode = Ground;
                        continue;
                    }
                    let end = if c == 7 {
                        1
                    } else if self.buffer.ends_with(b"\x1b\\") {
                        2
                    } else {
                        0
                    };
                    let command = self.buffer.starts_with(b"7502;");
                    let paste_ack = self.buffer.starts_with(b"7503;");
                    let native = self.buffer.starts_with(b"7501;") || command || paste_ack;
                    if self.buffer.len() + 2 > if command { 64 * 1024 } else { MAX_PENDING } {
                        if !native {
                            output.extend(b"\x1b]");
                            output.extend(&self.buffer);
                        }
                        self.mode = if end != 0 {
                            Ground
                        } else if native {
                            Discard
                        } else {
                            OversizeOsc
                        };
                        self.buffer.clear();
                    } else if end != 0 {
                        let payload = &self.buffer[..self.buffer.len() - end];
                        if paste_ack {
                            if let Some((nonce, accepted)) = std::str::from_utf8(&payload[5..]).ok().and_then(|s| s.split_once(';'))
                                && !nonce.is_empty() && nonce.len() <= 64 && nonce.bytes().all(|c| c.is_ascii_hexdigit())
                                && matches!(accepted, "0" | "1") {
                                emit(ShellEvent::PasteAcknowledged { nonce: nonce.into(), accepted: accepted == "1" });
                            }
                        } else if command {
                            if let Some(command) = parse_command(&payload[5..]) { emit(ShellEvent::Command(command)); }
                        } else if native {
                            if payload == b"7501;?" {
                                reply();
                            } else if let Some(report) = std::str::from_utf8(&payload[5..])
                                .ok()
                                .and_then(crate::program_status::Report::parse)
                            {
                                let root_idle = report.root_idle();
                                self.reported_program = true;
                                let changed = self.records.apply(report);
                                let active = self.records.active();
                                pending_program |= changed || active != self.owns_state;
                                self.owns_state = active;
                                if root_idle && pending_program {
                                    emit(self.program_event(true));
                                    pending_program = false;
                                }
                            }
                        } else {
                            if pending_program {
                                emit(self.program_event(false));
                                pending_program = false;
                            }
                            output.extend(b"\x1b]");
                            output.extend(&self.buffer);
                            let prompt = payload == b"133;A" || payload.starts_with(b"133;A;");
                            if (prompt || payload.starts_with(b"133;C") || payload.starts_with(b"133;D"))
                                && self.progress.take().is_some()
                            {
                                emit(ShellEvent::Progress(None));
                            }
                            if let Some(progress) = parse_progress(payload, self.progress) {
                                self.progress = progress;
                                emit(ShellEvent::Progress(progress));
                            } else if self.records.active() && prompt {
                                if self.records.prompt() {
                                    self.owns_state = self.records.active();
                                    emit(self.program_event(false));
                                }
                            } else if let Some(event) = parse_osc133(payload) {
                                match event {
                                    ShellEvent::CommandStarted => {
                                        // Hand the legacy summary back to the shell. Terminal
                                        // records survive until replaced, cleared or reset.
                                        self.owns_state = false;
                                        emit(event);
                                    }
                                    ShellEvent::CommandFinished { .. } if self.owns_state => {}
                                    _ => emit(event),
                                }
                            }
                        }
                        self.buffer.clear();
                        self.mode = Ground;
                    }
                }
                OversizeOsc | OversizeEscape => {
                    // Preserve legacy recovery from an unterminated oversized OSC.
                    if self.mode == OversizeEscape && c == b']' {
                        self.buffer.clear();
                        self.mode = Osc;
                    } else if c == 0x1b {
                        self.mode = OversizeEscape;
                    } else {
                        if self.mode == OversizeEscape {
                            output.push(0x1b);
                        }
                        output.push(c);
                        self.mode = if matches!(c, 7 | 0x18 | 0x1a)
                            || (self.mode == OversizeEscape && c == b'\\')
                        {
                            Ground
                        } else {
                            OversizeOsc
                        };
                    }
                }
                String | StringEscape | Discard | DiscardEscape => {
                    let discard = matches!(self.mode, Discard | DiscardEscape);
                    let esc = matches!(self.mode, StringEscape | DiscardEscape);
                    if !discard {
                        output.push(c);
                    }
                    self.mode = if matches!(c, 7 | 0x18 | 0x1a) || (esc && c == b'\\') {
                        Ground
                    } else if c == 0x1b {
                        if discard { DiscardEscape } else { StringEscape }
                    } else if discard {
                        Discard
                    } else {
                        OversizeOsc
                    };
                }
            }
        }
        if pending_program { emit(self.program_event(false)); }
    }
    fn program_event(&self, root_idle: bool) -> ShellEvent {
        ShellEvent::Program { records: self.records.snapshot(), state: self.records.summary(), active: self.owns_state, root_idle }
    }

    pub fn reported_program(&self) -> bool { self.reported_program }

    pub fn process_exit(&mut self) -> Option<ShellEvent> {
        if !self.records.prompt() { return None; }
        self.owns_state = self.records.active();
        Some(self.program_event(false))
    }

    pub fn finish(&mut self, output: &mut Vec<u8>) {
        match self.mode {
            Mode::Escape | Mode::OversizeEscape => output.push(0x1b),
            Mode::Osc if !self.buffer.starts_with(b"7501;") && !self.buffer.starts_with(b"7502;") && !self.buffer.starts_with(b"7503;") => {
                output.extend(b"\x1b]");
                output.extend(&self.buffer);
            }
            _ => {}
        }
    }
}

///
///
fn parse_progress(payload: &[u8], last: Option<TerminalProgress>) -> Option<Option<TerminalProgress>> {
    let text = std::str::from_utf8(payload).ok()?;
    let mut parts = text.split(';');
    if parts.next()? != "9" || parts.next()? != "4" {
        return None;
    }
    let state = parts.next().unwrap_or("").trim();
    let percent = parts
        .next()
        .and_then(|p| p.trim().parse::<u64>().ok())
        .map(|p| p.min(100) as u8);
    let kept = percent.or(last.and_then(|p| p.percent));
    let (state, percent) = match state {
        "" | "0" => return Some(None),
        "1" => (ProgressState::Normal, Some(percent.unwrap_or(0))),
        "2" => (ProgressState::Error, kept),
        "3" => (ProgressState::Indeterminate, None),
        "4" => (ProgressState::Paused, kept),
        _ => return None,
    };
    Some(Some(TerminalProgress { state, percent }))
}

fn parse_osc133(payload: &[u8]) -> Option<ShellEvent> {
    let text = std::str::from_utf8(payload).ok()?;
    let mut parts = text.split(';');
    let code = parts.next()?;

    if matches!(code, "0" | "1" | "2") {
        let title = sanitize_title(strip_spinner(text.split_once(';')?.1));
        return (!title.is_empty()).then_some(ShellEvent::TitleChanged(title));
    }

    if code != "133" {
        return None;
    }
    match parts.next()? {
        "C" => Some(ShellEvent::CommandStarted),
        "D" => {
            let code = parts.next().and_then(|s| s.trim().parse::<i32>().ok());
            Some(ShellEvent::CommandFinished { code })
        }
        _ => None,
    }
}

///
///
/// ```text
/// 1.02s  '✳ Claude Code'
/// 1.07s  '⠂ Claude Code'
/// 2.03s  '⠐ Claude Code'
/// ```
///
///
fn strip_spinner(title: &str) -> &str {
    let rest = title.trim_start_matches(is_spinner_glyph);
    if rest.len() == title.len() {
        return title; // No leading animation characters
    }
    let trimmed = rest.trim_start();
    if trimmed.len() == rest.len() || trimmed.is_empty() {
        return title;
    }
    trimmed
}

fn is_spinner_glyph(c: char) -> bool {
    matches!(
        c,
        '\u{2800}'
            ..='\u{28FF}'
        | '✳' | '✻' | '✽' | '✢' | '✶' | '✺' | '✷' | '✴'
        | '◐' | '◓' | '◑' | '◒' | '◴' | '◷' | '◶' | '◵'
        | '◜' | '◝' | '◞' | '◟' | '●' | '○' | '·'
    )
}

#[cfg(test)]
mod tests {
    use texo_proto::model::MAX_TITLE;

    use super::*;

    fn scan(chunks: &[&[u8]]) -> Vec<ShellEvent> {
        let mut s = TerminalScanner::default();
        chunks.iter().flat_map(|c| s.feed(c)).collect()
    }

    #[test]
    fn a_command_start_marker_is_recognised() {
        assert_eq!(scan(&[b"\x1b]133;C\x07"]), vec![ShellEvent::CommandStarted]);
    }

    #[test]
    fn both_string_terminators_work() {
        assert_eq!(scan(&[b"\x1b]133;C\x07"]), scan(&[b"\x1b]133;C\x1b\\"]));
    }

    #[test]
    fn a_finish_marker_carries_the_exit_code() {
        assert_eq!(
            scan(&[b"\x1b]133;D;1\x07"]),
            vec![ShellEvent::CommandFinished { code: Some(1) }]
        );
        assert_eq!(
            scan(&[b"\x1b]133;D\x07"]),
            vec![ShellEvent::CommandFinished { code: None }]
        );
    }

    #[test]
    fn a_non_numeric_argument_is_treated_as_no_code() {
        assert_eq!(
            scan(&[b"\x1b]133;D;aid=7\x07"]),
            vec![ShellEvent::CommandFinished { code: None }]
        );
    }

    #[test]
    fn a_sequence_split_across_reads_is_still_recognised() {
        assert_eq!(
            scan(&[b"\x1b]13", b"3;", b"C", b"\x07"]),
            vec![ShellEvent::CommandStarted]
        );
        assert_eq!(
            scan(&[b"\x1b]133;D;42\x1b", b"\\"]),
            vec![ShellEvent::CommandFinished { code: Some(42) }]
        );
    }

    #[test]
    fn prompt_markers_are_deliberately_ignored() {
        assert_eq!(scan(&[b"\x1b]133;A\x07\x1b]133;B\x07"]), vec![]);
    }

    #[test]
    fn title_sequences_are_picked_up() {
        for code in ["0", "1", "2"] {
            assert_eq!(
                scan(&[format!("\x1b]{code};改 host.rs\x07").as_bytes()]),
                vec![ShellEvent::TitleChanged("改 host.rs".into())]
            );
        }
    }

    #[test]
    fn the_spinner_claude_puts_in_its_title_is_stripped() {
        for frame in ["✳", "⠂", "⠐"] {
            assert_eq!(
                scan(&[format!("\x1b]0;{frame} Claude Code\x07").as_bytes()]),
                vec![ShellEvent::TitleChanged("Claude Code".into())],
                "{frame}"
            );
        }
    }

    #[test]
    fn a_title_that_is_only_a_spinner_is_left_alone() {
        assert_eq!(
            scan(&[b"\x1b]0;\xe2\x9c\xb3\x07"]),
            vec![ShellEvent::TitleChanged("✳".into())]
        );
    }

    #[test]
    fn real_titles_that_merely_start_with_punctuation_are_not_eaten() {
        for title in ["/Users/demo/proton", "- 跑测试", "~/src ⠂ build", "●在线"] {
            assert_eq!(
                scan(&[format!("\x1b]2;{title}\x07").as_bytes()]),
                vec![ShellEvent::TitleChanged(title.into())],
                "{title}"
            );
        }
    }

    #[test]
    fn a_title_containing_semicolons_survives() {
        assert_eq!(
            scan(&[b"\x1b]2;fix: a; then b\x07"]),
            vec![ShellEvent::TitleChanged("fix: a; then b".into())]
        );
    }

    #[test]
    fn an_empty_title_is_ignored() {
        assert_eq!(scan(&[b"\x1b]2;\x07"]), vec![]);
        assert_eq!(scan(&[b"\x1b]2;   \x07"]), vec![]);
    }

    #[test]
    fn other_osc_sequences_are_left_alone() {
        assert_eq!(scan(&[b"\x1b]52;c;aGVsbG8=\x07"]), vec![]);
        assert_eq!(scan(&[b"\x1b]10;?\x07"]), vec![]);
    }

    #[test]
    fn ordinary_output_produces_nothing() {
        assert_eq!(scan(&[b"hello world\r\n$ ls -la\r\n"]), vec![]);
        assert_eq!(scan(&[b"\x1b[2J\x1b[1;1H\x1b[31mred\x1b[0m"]), vec![]);
    }

    #[test]
    fn an_escape_inside_the_payload_does_not_end_it_early() {
        assert_eq!(
            scan(&[b"\x1b]0;a\x1bb\x07\x1b]133;C\x07"]),
            vec![
                ShellEvent::TitleChanged("ab".into()),
                ShellEvent::CommandStarted
            ]
        );
    }

    #[test]
    fn control_characters_are_stripped_from_titles() {
        //
        assert_eq!(
            scan(&[b"\x1b]2;\x08\x0bleg\x0bit\x1b\\"]),
            vec![ShellEvent::TitleChanged("legit".into())]
        );
    }

    #[test]
    fn a_long_title_is_capped_not_dropped() {
        let long = format!("\x1b]2;{}\x07", "x".repeat(1000));
        assert_eq!(
            scan(&[long.as_bytes()]),
            vec![ShellEvent::TitleChanged("x".repeat(MAX_TITLE))]
        );
    }

    #[test]
    fn a_title_longer_than_the_osc_buffer_is_dropped_entirely() {
        let absurd = format!("\x1b]2;{}\x07", "x".repeat(MAX_PENDING + 100));
        assert_eq!(scan(&[absurd.as_bytes()]), vec![]);
    }

    #[test]
    fn several_markers_in_one_chunk_all_come_out() {
        assert_eq!(
            scan(&[b"\x1b]133;C\x07building...\r\n\x1b]133;D;0\x07"]),
            vec![
                ShellEvent::CommandStarted,
                ShellEvent::CommandFinished { code: Some(0) }
            ]
        );
    }

    #[test]
    fn a_runaway_sequence_does_not_grow_without_bound() {
        let mut s = TerminalScanner::default();
        s.feed(b"\x1b]");
        for _ in 0..100 {
            s.feed(&vec![b'x'; 1024]);
        }
        assert_eq!(s.feed(b"\x1b]133;C\x07"), vec![ShellEvent::CommandStarted]);
    }
    fn progress(state: ProgressState, percent: Option<u8>) -> ShellEvent {
        ShellEvent::Progress(Some(TerminalProgress { state, percent }))
    }

    #[test]
    fn progress_reports_are_recognised_and_still_reach_the_terminal() {
        let mut s = TerminalScanner::default();
        let mut view = Vec::new();
        let mut events = Vec::new();
        let input = b"a\x1b]9;4;1;42\x1b\\b\x1b]9;4;3\x07c\x1b]9;4;0\x07";
        s.process(input, &mut view, |e| events.push(e), || {});
        assert_eq!(view, input);
        assert_eq!(
            events,
            vec![
                progress(ProgressState::Normal, Some(42)),
                progress(ProgressState::Indeterminate, None),
                ShellEvent::Progress(None),
            ]
        );
    }

    #[test]
    fn every_progress_report_is_forwarded_even_when_unchanged() {
        assert_eq!(
            scan(&[b"\x1b]9;4;1;5\x07\x1b]9;4;1;5\x07"]),
            vec![progress(ProgressState::Normal, Some(5)), progress(ProgressState::Normal, Some(5))]
        );
    }

    #[test]
    fn progress_split_across_reads_is_reassembled() {
        assert_eq!(
            scan(&[b"\x1b]9;", b"4;1;", b"7", b"\x1b", b"\\"]),
            vec![progress(ProgressState::Normal, Some(7))]
        );
    }

    #[test]
    fn error_and_pause_keep_the_last_percent_when_omitted() {
        assert_eq!(
            scan(&[b"\x1b]9;4;1;60\x07\x1b]9;4;2\x07\x1b]9;4;4;\x07\x1b]9;4;4;70\x07"]),
            vec![
                progress(ProgressState::Normal, Some(60)),
                progress(ProgressState::Error, Some(60)),
                progress(ProgressState::Paused, Some(60)),
                progress(ProgressState::Paused, Some(70)),
            ]
        );
        assert_eq!(scan(&[b"\x1b]9;4;2\x07"]), vec![progress(ProgressState::Error, None)]);
    }

    #[test]
    fn out_of_range_and_missing_percent_are_normalised() {
        assert_eq!(
            scan(&[b"\x1b]9;4;1;250\x07\x1b]9;4;1\x07\x1b]9;4;1;x\x07\x1b]9;4;3;50\x07"]),
            vec![
                progress(ProgressState::Normal, Some(100)),
                progress(ProgressState::Normal, Some(0)),
                progress(ProgressState::Normal, Some(0)),
                progress(ProgressState::Indeterminate, None),
            ]
        );
        assert_eq!(scan(&[b"\x1b]9;4\x07"]), vec![ShellEvent::Progress(None)], "程序报的清除照转，去重在上报线程");
        assert_eq!(scan(&[b"\x1b]9;4;1;9\x07\x1b]9;4\x07"]).last(), Some(&ShellEvent::Progress(None)));
    }

    #[test]
    fn notifications_and_unknown_states_are_not_progress() {
        assert_eq!(scan(&[b"\x1b]9;4 errors found\x07"]), vec![]);
        assert_eq!(scan(&[b"\x1b]9;40;1;5\x07"]), vec![]);
        assert_eq!(scan(&[b"\x1b]9;4;9;5\x07"]), vec![]);
        assert_eq!(scan(&[b"\x1b]99;4;1;5\x07"]), vec![]);
    }

    #[test]
    fn command_boundaries_clear_a_leftover_progress_bar_once() {
        assert_eq!(scan(&[b"\x1b]133;C\x07"]), vec![ShellEvent::CommandStarted]);
        assert_eq!(
            scan(&[b"\x1b]133;C\x07\x1b]9;4;1;30\x07\x1b]133;D;130\x07\x1b]133;A\x07"]),
            vec![
                ShellEvent::CommandStarted,
                progress(ProgressState::Normal, Some(30)),
                ShellEvent::Progress(None),
                ShellEvent::CommandFinished { code: Some(130) },
            ]
        );
        assert_eq!(
            scan(&[b"\x1b]9;4;3\x07\x1b]133;A\x07"]),
            vec![progress(ProgressState::Indeterminate, None), ShellEvent::Progress(None)]
        );
    }

    #[test]
    fn a_terminal_reset_clears_progress() {
        assert_eq!(
            scan(&[b"\x1b]9;4;1;10\x07\x1bc\x1bc"]),
            vec![progress(ProgressState::Normal, Some(10)), ShellEvent::Progress(None)]
        );
    }

}

#[cfg(test)]
mod program_tests {
    use super::*;
    use texo_proto::{REVIEW_PENDING_REASON, SessionState};

    #[test]
    fn queries_are_consumed_once_and_records_keep_their_identity() {
        let mut scanner = TerminalScanner::default();
        let mut view = Vec::new();
        let mut replies = 0;
        let mut states = Vec::new();
        let input = b"pre\x1b]7501;?\x1b\\\x1b]7501;state=working:progress=33\x07\
            \x1b]7501;state=blocked:kind=permission:id=worker\x07\
            \x1b]7501;state=done:id=worker\x07\
            \x1b]7501;state=done\x07\x1b]133;D;0\x07\x1b]133;A\x07post";
        for c in input {
            scanner.process(
                &[*c],
                &mut view,
                |e| {
                    if let ShellEvent::Program { state, .. } = e {
                        states.push(state);
                    }
                },
                || replies += 1,
            );
        }
        assert_eq!(replies, 1);
        assert_eq!(view, b"pre\x1b]133;D;0\x07\x1b]133;A\x07post");
        assert_eq!(
            states[0],
            SessionState::Busy {
                what: Some("33%".into())
            }
        );
        assert_eq!(
            states[1],
            SessionState::Waiting {
                why: Some("等待审批".into())
            }
        );
        assert_eq!(states[2], states[0]);
        assert_eq!(
            states.last(),
            Some(&SessionState::Waiting {
                why: Some(REVIEW_PENDING_REASON.into())
            })
        );
    }

    #[test]
    fn invalid_records_cannot_change_status_or_answer_queries() {
        let mut scanner = TerminalScanner::default();
        let mut view = Vec::new();
        for input in [
            &b"\x1b]7501;state=done:id=/child\x07"[..],
            b"\x1b]7501;state=done:title=Gwo=\x07",
            b"\x1b]7501;state=zzz\x07",
            b"\x1b]7501;state=working:msg=@@==:title=!!!\x18",
            b"\x1bPtmux;\x1b\x1b]7501;?\x1b\x1b\\\x1b\\",
        ] {
            scanner.process(
                input,
                &mut view,
                |_| panic!("unexpected event"),
                || panic!("unexpected reply"),
            );
        }
    }

}

#[cfg(test)]
mod command_tests {
    use super::*;
    #[test]
    fn command_roundtrip_is_exact_and_private_across_every_split() {
        let input = b"before\x1b]7502;FOO='a b' python app.py | tee log\\x3bprintf '\\\\n'\\x0aecho \xe4\xbd\xa0\xe5\xa5\xbd;/work/a b\x07after";
        for split in 0..=input.len() {
            let mut scanner = TerminalScanner::default();
            let mut out = Vec::new();
            let mut events = Vec::new();
            scanner.process(&input[..split], &mut out, &mut |event| events.push(event), &mut || {});
            scanner.process(&input[split..], &mut out, &mut |event| events.push(event), &mut || {});
            assert_eq!(out, b"beforeafter");
            let [ShellEvent::Command(record)] = events.as_slice() else { panic!("{events:?}"); };
            assert_eq!(record.cwd.to_str(), Some("/work/a b"));
            assert!(record.command.contains("| tee log;printf"));
            assert!(record.command.contains("\necho 你好"));
        }
    }
    #[test]
    fn invalid_control_relative_directory_and_truncation_are_never_recorded() {
        for line in ["echo hi;relative", "echo\\x1bhi;/work", "echo\\x00hi;/work", "echo\\xqq;/work", "x;/bad\\x0apath"] {
            assert!(parse_command(line.as_bytes()).is_none(), "{line}");
        }
        let long = format!("{};/work", "x".repeat(8193));
        assert!(parse_command(long.as_bytes()).is_none());
    }
}

#[cfg(test)]
mod program_record_tests {
    use super::*;
    use texo_proto::program_status::{BlockKind, ProgramRecord, ProgramState};

    fn report(scanner: &mut TerminalScanner, body: &str) -> Vec<ProgramRecord> {
        let events = scanner.feed(format!("\x1b]7501;{body}\x07").as_bytes());
        let [ShellEvent::Program { records, .. }] = &events[..] else { panic!("{events:?}") };
        records.clone()
    }

    #[test]
    fn program_records_preserve_background_changes_and_resolve_nearest_app() {
        let mut scanner = TerminalScanner::default();
        report(&mut scanner, "state=idle:app=tool:msg=cmVhZHk=");
        report(&mut scanner, "state=working:id=job:app=worker");
        report(&mut scanner, "state=blocked:kind=auth:id=job/task:title=VGVzdA:progress=0:msg=bG9naW4=");
        let rows = report(&mut scanner, "state=done:id=other:msg=ZmluaXNoZWQ=");
        assert_eq!(rows.len(), 4);
        let child = &rows[0];
        assert_eq!(child.id, "job/task");
        assert_eq!(child.kind, Some(BlockKind::Auth));
        assert_eq!(child.title.as_deref(), Some("Test"));
        assert_eq!(child.msg.as_deref(), Some("login"));
        assert_eq!(child.progress, Some(0));
        assert_eq!(child.inherited_app.as_deref(), Some("worker"));
        let rows = report(&mut scanner, "state=working:id=job");
        assert_eq!(rows[0].inherited_app.as_deref(), Some("tool"));
        let rows = report(&mut scanner, "state=clear:id=job");
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].msg.as_deref(), Some("finished"));
        assert_eq!(rows[1].msg.as_deref(), Some("ready"));
        assert!(report(&mut scanner, "state=clear").is_empty());
    }

    #[test]
    fn program_records_survive_commands_but_only_results_survive_exit() {
        let mut scanner = TerminalScanner::default();
        report(&mut scanner, "state=error:id=test:msg=ZmFpbA==");
        report(&mut scanner, "state=done:id=build:msg=b2s=");
        scanner.feed(b"\x1b]133;A\x07\x1b]133;C\x07");
        let rows = report(&mut scanner, "state=working:id=next:progress=100");
        assert_eq!(rows.len(), 3);
        let Some(ShellEvent::Program { records, .. }) = scanner.process_exit() else { panic!() };
        assert_eq!(records.iter().map(|r| (r.state, r.msg.as_deref())).collect::<Vec<_>>(),
            [(ProgramState::Done, Some("ok")), (ProgramState::Error, Some("fail"))]);
        assert!(matches!(scanner.feed(b"\x1bc").as_slice(), [ShellEvent::Program { records, .. }] if records.is_empty()));
    }
}
