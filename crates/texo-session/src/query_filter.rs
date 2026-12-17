//! Feed complete control sequences to the authoritative VT engine before viewers.
//! A query answered by the owner must never reach another terminal that can answer it.
#[derive(Default)]
pub(crate) struct QueryFilter {
    pending: Vec<u8>,
    state: State,
    passthrough: bool,
}

#[derive(Default)]
enum State {
    #[default]
    Ground,
    Escape,
    Intermediate,
    Csi,
    String {
        osc: bool,
        esc: bool,
    },
}

impl QueryFilter {
    pub(crate) fn feed(
        &mut self,
        bytes: Vec<u8>,
        mut feed: impl FnMut(&[u8], bool) -> bool,
    ) -> Vec<u8> {
        let mut visible = Vec::with_capacity(bytes.len());
        let mut plain = Vec::new();
        for byte in bytes {
            if matches!(self.state, State::Ground) {
                if byte != 0x1b {
                    plain.push(byte);
                    continue;
                }
                if !plain.is_empty() {
                    feed(&plain, true);
                    visible.extend_from_slice(&plain);
                    plain.clear();
                }
                self.pending.push(byte);
                self.state = State::Escape;
                continue;
            }
            if byte == 0x1b && matches!(self.state, State::Escape | State::Intermediate | State::Csi) {
                // ESC aborts the previous sequence in the VT parser. Ground both
                // parsers with CAN before withholding a following answered query;
                // otherwise a viewer would retain the abandoned CSI/ESC prefix.
                self.pending.push(0x18);
                feed(&self.pending, false);
                visible.extend_from_slice(&self.pending);
                self.pending.clear();
                self.pending.push(byte);
                self.state = State::Escape;
                self.passthrough = false;
                continue;
            }
            self.pending.push(byte);
            self.state = match self.state {
                State::Escape => match byte {
                    b'[' => State::Csi,
                    b']' => State::String {
                        osc: true,
                        esc: false,
                    },
                    b'P' | b'_' | b'^' | b'X' => State::String {
                        osc: false,
                        esc: false,
                    },
                    0x20..=0x2f => State::Intermediate,
                    _ => State::Ground,
                },
                State::Intermediate => {
                    if (0x30..=0x7e).contains(&byte) {
                        State::Ground
                    } else {
                        State::Intermediate
                    }
                }
                State::Csi => {
                    if (0x40..=0x7e).contains(&byte) {
                        State::Ground
                    } else {
                        State::Csi
                    }
                }
                State::String { osc, esc } => {
                    if (osc && byte == 7) || (esc && byte == b'\\') {
                        State::Ground
                    } else {
                        State::String {
                            osc,
                            esc: byte == 0x1b,
                        }
                    }
                }
                State::Ground => unreachable!(),
            };
            let complete = matches!(self.state, State::Ground);
            if complete || self.pending.len() >= 4096 {
                // Oversized strings (images, etc.) stay streaming and bounded.
                // Viewers alone answer such strings; the owner suppresses its callback.
                if !complete {
                    self.passthrough = true;
                }
                let answered = feed(&self.pending, !self.passthrough);
                if !answered || self.passthrough {
                    visible.extend_from_slice(&self.pending);
                }
                self.pending.clear();
                if complete {
                    self.passthrough = false;
                }
            }
        }
        if !plain.is_empty() {
            feed(&plain, true);
            visible.extend_from_slice(&plain);
        }
        visible
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn escape_aborts_pending_sequences_before_an_answered_query() {
        for prefix in [b"\x1b".as_slice(), b"\x1b[1", b"\x1b("] {
            for split in 0..=prefix.len() + 5 {
                let bytes = [prefix, b"\x1b[6n", b"visible"].concat();
                let mut filter = QueryFilter::default();
                let mut answered = 0;
                let mut feed = |part: &[u8], enabled: bool| {
                    let query = enabled && part == b"\x1b[6n";
                    answered += usize::from(query);
                    query
                };
                let mut visible = filter.feed(bytes[..split].to_vec(), &mut feed);
                visible.extend(filter.feed(bytes[split..].to_vec(), &mut feed));
                assert_eq!(answered, 1, "prefix {prefix:?}, split {split}");
                assert!(visible.ends_with(b"visible"));
                assert!(!visible.windows(4).any(|part| part == b"\x1b[6n"));
            }
        }
    }
    #[test]
    fn answered_queries_split_across_chunks_never_reach_viewers() {
        let mut filter = QueryFilter::default();
        let mut feed = |data: &[u8], _: bool| data == b"\x1b[6n";
        assert_eq!(filter.feed(b"hello\x1b[".to_vec(), &mut feed), b"hello");
        assert_eq!(
            filter.feed(b"6nworld\x1b[31mred".to_vec(), &mut feed),
            b"world\x1b[31mred"
        );
    }
    #[test]
    fn oversized_strings_stream_verbatim_without_unbounded_retention() {
        let mut filter = QueryFilter::default();
        let bytes = [b"\x1b]".as_slice(), &vec![b'x'; 10000], b"\x1b\\"].concat();
        assert_eq!(filter.feed(bytes.clone(), |_, answer| !answer), bytes);
        assert!(filter.pending.is_empty());
    }
}
