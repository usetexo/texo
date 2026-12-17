//! Receipt-only cursor for an already admitted original stream-host socket.
//!
//! Older hosts replayed one complete NDJSON record per Output, even when it
//! exceeded the normal 4 MiB attach frame limit. This observer never publishes
//! those records as frames or history. It visits Output payload slices with a
//! fixed header/cursor, so its caller can find the private nonce ACK without
//! buffering a large frame. The generic HostFrame codec is deliberately unchanged.
use texo_proto::attach::{FrameError, MAX_PAYLOAD};

// Same finite scale as the existing read-only history reply allowance. This is
// a total declared-payload budget for the entire receipt drain, including ACKs;
// it is not a new unlimited history/frame allowance. All other consumers retain
// their normal limits, and the caller retains its existing ten-second deadline.
pub(crate) const MAX_DRAIN_PAYLOAD: usize = 64 * 1024 * 1024;

#[derive(Default)]
pub(crate) struct Frames {
    header: [u8; 5],
    header_bytes: usize,
    remaining: usize,
    total_payload: usize,
    output: bool,
}

impl Frames {
    pub(crate) fn at_boundary(&self) -> bool {
        self.header_bytes == 0
    }

    pub(crate) fn feed(
        &mut self,
        mut bytes: &[u8],
        mut output: impl FnMut(&[u8]),
    ) -> Result<(), FrameError> {
        while !bytes.is_empty() {
            if self.header_bytes < self.header.len() {
                let n = bytes.len().min(self.header.len() - self.header_bytes);
                self.header[self.header_bytes..self.header_bytes + n].copy_from_slice(&bytes[..n]);
                self.header_bytes += n;
                bytes = &bytes[n..];
                if self.header_bytes < self.header.len() {
                    break;
                }
                let tag = self.header[0];
                let length = u32::from_be_bytes(self.header[1..].try_into().unwrap()) as usize;
                let limit = match tag {
                    0x81 => MAX_DRAIN_PAYLOAD, // Output: original host's private stream.
                    0x82 | 0x85 => MAX_PAYLOAD, // Restore / History: no compatibility exception.
                    0x83 | 0x84 => {
                        if length != 4 {
                            return Err(FrameError::BadPayload {
                                tag: if tag == 0x83 { "Size" } else { "Exited" },
                                want: 4,
                                got: length,
                            });
                        }
                        MAX_PAYLOAD
                    }
                    other => return Err(FrameError::UnknownTag(other)),
                };
                if length > limit {
                    return Err(FrameError::TooLarge { got: length, limit });
                }
                if length > MAX_DRAIN_PAYLOAD - self.total_payload {
                    return Err(FrameError::TooLarge {
                        got: self.total_payload + length,
                        limit: MAX_DRAIN_PAYLOAD,
                    });
                }
                self.total_payload += length;
                self.remaining = length;
                self.output = tag == 0x81;
                if length == 0 {
                    self.header_bytes = 0;
                    continue;
                }
            }
            let n = bytes.len().min(self.remaining);
            if self.output && n > 0 {
                output(&bytes[..n]);
            }
            self.remaining -= n;
            bytes = &bytes[n..];
            if self.remaining == 0 {
                self.header_bytes = 0;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use texo_proto::attach::HostFrame;

    fn header(tag: u8, length: usize) -> Vec<u8> {
        let mut out = vec![tag];out.extend_from_slice(&(length as u32).to_be_bytes());out
    }

    #[test]
    fn streaming_large_output_uses_only_a_fixed_cursor_and_preserves_each_byte() {
        assert!(std::mem::size_of::<Frames>() <= 48);
        let size = 20 * 1024 * 1024 + 3;
        let mut cursor = Frames::default();let mut received = 0;let mut sum = 0;
        for byte in header(0x81,size) { cursor.feed(&[byte], |_| panic!("header is not output")).unwrap(); }
        assert!(!cursor.at_boundary());
        let block = [b'x';8192];
        while received < size {
            let n = block.len().min(size-received);
            cursor.feed(&block[..n], |part| {assert!(part.len()<=8192);received+=part.len();sum+=part.iter().map(|v|*v as usize).sum::<usize>();}).unwrap();
        }
        assert_eq!(received,size);assert_eq!(sum,size*b'x' as usize);assert!(cursor.at_boundary());
        assert_eq!(cursor.total_payload,size);
    }

    #[test]
    fn ordinary_host_codec_records_have_identical_boundaries_and_only_output_is_observed() {
        let frames=[HostFrame::Output("原文 e\u{301}\n".as_bytes().to_vec()),HostFrame::History(b"not ACK\n".to_vec()),
            HostFrame::Restore(b"not ACK\n".to_vec()),HostFrame::Size{cols:80,rows:24},HostFrame::Exited{code:-1},HostFrame::Output(Vec::new())];
        let wire:Vec<u8>=frames.iter().flat_map(HostFrame::to_bytes).collect();
        for step in 1..=wire.len() {
            let mut cursor=Frames::default();let mut actual=Vec::new();
            for part in wire.chunks(step) {cursor.feed(part,|bytes|actual.extend_from_slice(bytes)).unwrap();}
            assert_eq!(actual,"原文 e\u{301}\n".as_bytes());assert!(cursor.at_boundary());
        }
    }

    #[test]
    fn all_partial_headers_or_payloads_remain_incomplete_even_after_a_valid_record() {
        let frame=HostFrame::Output(b"small\n".to_vec()).to_bytes();
        for end in 1..frame.len() {
            let mut cursor=Frames::default();cursor.feed(&frame,|_|{}).unwrap();
            cursor.feed(&frame[..end],|_|{}).unwrap();assert!(!cursor.at_boundary());
        }
    }

    #[test]
    fn only_output_has_the_bounded_legacy_exception_and_control_shapes_stay_exact() {
        for (tag,length) in [(0xff,0),(0x01,0),(0x82,MAX_PAYLOAD+1),(0x85,MAX_PAYLOAD+1),
            (0x81,MAX_DRAIN_PAYLOAD+1),(0x83,0),(0x83,8),(0x84,3),(0x84,5)] {
            assert!(Frames::default().feed(&header(tag,length),|_|{}).is_err(),"tag={tag:x} length={length}");
        }
        assert!(HostFrame::decode(&header(0x81,MAX_PAYLOAD+1)).is_err(),"shared codec remains 4 MiB");
        assert!(Frames::default().feed(&header(0x81,MAX_PAYLOAD+1),|_|{}).is_ok());
    }

    #[test]
    fn cumulative_payload_budget_cannot_be_reset_with_more_frames() {
        let mut cursor=Frames::default();cursor.feed(&header(0x81,MAX_DRAIN_PAYLOAD),|_|{}).unwrap();
        let block=[0;16384];for _ in 0..MAX_DRAIN_PAYLOAD/block.len(){cursor.feed(&block,|_|{}).unwrap();}
        assert!(cursor.at_boundary());assert!(cursor.feed(&header(0x81,1),|_|{}).is_err());
    }
}
