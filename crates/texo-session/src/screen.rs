//!
//!

use std::collections::VecDeque;

///
pub trait ScreenState {
    fn feed_for_viewers(&mut self, bytes: Vec<u8>) -> Vec<u8> { self.feed(&bytes); bytes }
    fn set_pty_writer(&mut self, _writer: Box<dyn Fn(Vec<u8>) + Send>) {}
    fn capture(&mut self, _styled: bool, _history: bool) -> anyhow::Result<(String, (u16, u16))> {
        anyhow::bail!("Terminal state does not support screen capture")
    }
    fn feed(&mut self, bytes: &[u8]);

    fn bracketed_paste(&self) -> bool { false }

    fn resize(&mut self, cols: u16, rows: u16);

    ///
    fn restore_bytes(&mut self) -> Vec<u8>;

    ///
    ///
    /// See [`crate::vt::GhosttyScreen`].
    fn history_bytes(&mut self) -> Vec<u8> {
        Vec::new()
    }
}

///
///
pub struct RawTail {
    buf: VecDeque<u8>,
    cap: usize,
}

impl RawTail {
    pub fn new(cap: usize) -> Self {
        Self {
            buf: VecDeque::with_capacity(cap.min(64 * 1024)),
            cap,
        }
    }

}

impl Default for RawTail {
    fn default() -> Self {
        Self::new(256 * 1024)
    }
}

impl ScreenState for RawTail {
    fn feed(&mut self, bytes: &[u8]) {
        let bytes = if bytes.len() >= self.cap {
            &bytes[bytes.len() - self.cap..]
        } else {
            bytes
        };
        let overflow = (self.buf.len() + bytes.len()).saturating_sub(self.cap);
        self.buf.drain(..overflow);
        self.buf.extend(bytes);
    }

    fn resize(&mut self, _cols: u16, _rows: u16) {
    }

    fn restore_bytes(&mut self) -> Vec<u8> {
        self.buf.iter().copied().collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_short_stream_replays_verbatim() {
        let mut s = RawTail::new(64);
        s.feed(b"hello ");
        s.feed(b"world");
        assert_eq!(s.restore_bytes(), b"hello world");
    }

    #[test]
    fn the_buffer_keeps_the_tail_and_stays_within_cap() {
        let mut s = RawTail::new(8);
        s.feed(b"0123456789abcdef");
        assert_eq!(s.restore_bytes(), b"89abcdef");
    }

    #[test]
    fn a_single_oversized_write_keeps_only_its_tail() {
        let mut s = RawTail::new(4);
        s.feed(b"abcdefgh");
        assert_eq!(s.restore_bytes(), b"efgh");
    }

    #[test]
    fn incremental_writes_evict_from_the_front() {
        let mut s = RawTail::new(4);
        for b in b"abcdefgh" {
            s.feed(&[*b]);
        }
        assert_eq!(s.restore_bytes(), b"efgh");
    }

    #[test]
    fn resize_does_not_disturb_the_buffer() {
        let mut s = RawTail::new(16);
        s.feed(b"abc");
        s.resize(200, 50);
        assert_eq!(s.restore_bytes(), b"abc");
    }
}
