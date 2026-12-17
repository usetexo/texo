//!
//!

use std::fmt;

pub const MAX_PAYLOAD: usize = 4 * 1024 * 1024;

pub const MAX_INPUT_PAYLOAD: usize = 18 * 1024 * 1024;

const HEADER: usize = 1 + 4;

#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum FrameError {
    #[error("Unknown frame tag 0x{0:02x}")]
    UnknownTag(u8),
    #[error("Payload is {got} bytes, exceeding the {limit} byte limit")]
    TooLarge { got: usize, limit: usize },
    #[error("{tag} frame payload must be {want} bytes; got {got}")]
    BadPayload {
        tag: &'static str,
        want: usize,
        got: usize,
    },
}

#[derive(Clone, PartialEq, Eq)]
pub enum ClientFrame {
    Input(Vec<u8>),
    /// Literal command paste, guarded by the host at the ordered PTY writer.
    PasteShellCommand(Vec<u8>),
    Resize { cols: u16, rows: u16 },
    Detach,
    /// Opt-in stream-host probe. The nonce response is private to this attach
    /// connection; neither the runtime nor other clients receive this command.
    /// After Input, its response is an ordered barrier proving the preceding
    /// complete Input reached the runtime's queue (not execution).
    ProbeAgentInput { nonce: [u8; 16] },
}

#[derive(Clone, PartialEq, Eq)]
pub enum HostFrame {
    /// Private acknowledgement, emitted only to a PasteShellCommand caller.
    ShellCommandPasted(bool),
    Output(Vec<u8>),
    ///
    Restore(Vec<u8>),
    ///
    ///
    History(Vec<u8>),
    Size { cols: u16, rows: u16 },
    Exited { code: i32 },
}

trait Frame: Sized {
    fn max_payload(_tag: u8) -> usize {
        MAX_PAYLOAD
    }
    fn tag(&self) -> u8;
    fn payload(&self) -> Vec<u8>;
    fn from_parts(tag: u8, payload: &[u8]) -> Result<Self, FrameError>;
}

const T_INPUT: u8 = 0x01;
const T_RESIZE: u8 = 0x02;
const T_DETACH: u8 = 0x03;
const T_PROBE_AGENT_INPUT: u8 = 0x04;

const T_PASTE_SHELL_COMMAND: u8 = 0x05;
const T_SHELL_COMMAND_PASTED: u8 = 0x86;

const T_OUTPUT: u8 = 0x81;
const T_RESTORE: u8 = 0x82;
const T_SIZE: u8 = 0x83;
const T_EXITED: u8 = 0x84;
const T_HISTORY: u8 = 0x85;

impl Frame for ClientFrame {
    fn max_payload(tag: u8) -> usize {
        if tag == T_INPUT {
            MAX_INPUT_PAYLOAD
        } else {
            MAX_PAYLOAD
        }
    }

    fn tag(&self) -> u8 {
        match self {
            Self::Input(_) => T_INPUT,
            Self::PasteShellCommand(_) => T_PASTE_SHELL_COMMAND,
            Self::Resize { .. } => T_RESIZE,
            Self::Detach => T_DETACH,
            Self::ProbeAgentInput { .. } => T_PROBE_AGENT_INPUT,
        }
    }

    fn payload(&self) -> Vec<u8> {
        match self {
            Self::Input(b) | Self::PasteShellCommand(b) => b.clone(),
            Self::Resize { cols, rows } => {
                let mut v = Vec::with_capacity(4);
                v.extend_from_slice(&cols.to_be_bytes());
                v.extend_from_slice(&rows.to_be_bytes());
                v
            }
            Self::Detach => Vec::new(),
            Self::ProbeAgentInput { nonce } => nonce.to_vec(),
        }
    }

    fn from_parts(tag: u8, payload: &[u8]) -> Result<Self, FrameError> {
        match tag {
            T_INPUT => Ok(Self::Input(payload.to_vec())),
            T_PASTE_SHELL_COMMAND => Ok(Self::PasteShellCommand(payload.to_vec())),
            T_RESIZE => {
                let (cols, rows) = read_size(payload, "Resize")?;
                Ok(Self::Resize { cols, rows })
            }
            T_DETACH => Ok(Self::Detach),
            T_PROBE_AGENT_INPUT => Ok(Self::ProbeAgentInput {
                nonce: payload.try_into().map_err(|_| FrameError::BadPayload {
                    tag: "ProbeAgentInput",
                    want: 16,
                    got: payload.len(),
                })?,
            }),
            other => Err(FrameError::UnknownTag(other)),
        }
    }
}

impl Frame for HostFrame {
    fn tag(&self) -> u8 {
        match self {
            Self::Output(_) => T_OUTPUT,
            Self::ShellCommandPasted(_) => T_SHELL_COMMAND_PASTED,
            Self::Restore(_) => T_RESTORE,
            Self::History(_) => T_HISTORY,
            Self::Size { .. } => T_SIZE,
            Self::Exited { .. } => T_EXITED,
        }
    }

    fn payload(&self) -> Vec<u8> {
        match self {
            Self::Output(b) | Self::Restore(b) | Self::History(b) => b.clone(),
            Self::ShellCommandPasted(accepted) => vec![u8::from(*accepted)],
            Self::Size { cols, rows } => {
                let mut v = Vec::with_capacity(4);
                v.extend_from_slice(&cols.to_be_bytes());
                v.extend_from_slice(&rows.to_be_bytes());
                v
            }
            Self::Exited { code } => code.to_be_bytes().to_vec(),
        }
    }

    fn from_parts(tag: u8, payload: &[u8]) -> Result<Self, FrameError> {
        match tag {
            T_OUTPUT => Ok(Self::Output(payload.to_vec())),
            T_SHELL_COMMAND_PASTED if payload == [0] => Ok(Self::ShellCommandPasted(false)),
            T_SHELL_COMMAND_PASTED if payload == [1] => Ok(Self::ShellCommandPasted(true)),
            T_RESTORE => Ok(Self::Restore(payload.to_vec())),
            T_HISTORY => Ok(Self::History(payload.to_vec())),
            T_SIZE => {
                let (cols, rows) = read_size(payload, "Size")?;
                Ok(Self::Size { cols, rows })
            }
            T_EXITED => {
                let bytes: [u8; 4] = payload.try_into().map_err(|_| FrameError::BadPayload {
                    tag: "Exited",
                    want: 4,
                    got: payload.len(),
                })?;
                Ok(Self::Exited {
                    code: i32::from_be_bytes(bytes),
                })
            }
            other => Err(FrameError::UnknownTag(other)),
        }
    }
}

fn read_size(payload: &[u8], tag: &'static str) -> Result<(u16, u16), FrameError> {
    let bytes: [u8; 4] = payload.try_into().map_err(|_| FrameError::BadPayload {
        tag,
        want: 4,
        got: payload.len(),
    })?;
    Ok((
        u16::from_be_bytes([bytes[0], bytes[1]]),
        u16::from_be_bytes([bytes[2], bytes[3]]),
    ))
}

macro_rules! codec {
    ($ty:ident) => {
        impl $ty {
            pub fn encode(&self, out: &mut Vec<u8>) {
                let payload = Frame::payload(self);
                out.push(Frame::tag(self));
                out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
                out.extend_from_slice(&payload);
            }

            pub fn to_bytes(&self) -> Vec<u8> {
                let mut v = Vec::new();
                self.encode(&mut v);
                v
            }

            ///
            pub fn decode(buf: &[u8]) -> Result<Option<(Self, usize)>, FrameError> {
                if buf.len() < HEADER {
                    return Ok(None);
                }
                let tag = buf[0];
                let len = u32::from_be_bytes([buf[1], buf[2], buf[3], buf[4]]) as usize;
                let limit = <Self as Frame>::max_payload(tag);
                if len > limit {
                    return Err(FrameError::TooLarge { got: len, limit });
                }
                if buf.len() < HEADER + len {
                    return Ok(None);
                }
                let frame = <Self as Frame>::from_parts(tag, &buf[HEADER..HEADER + len])?;
                Ok(Some((frame, HEADER + len)))
            }
        }
    };
}

codec!(ClientFrame);
codec!(HostFrame);

impl fmt::Debug for ClientFrame {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Input(b) => write!(f, "Input({} bytes)", b.len()),
            Self::PasteShellCommand(b) => write!(f, "PasteShellCommand({} bytes)", b.len()),
            Self::Resize { cols, rows } => write!(f, "Resize({cols}x{rows})"),
            Self::Detach => f.write_str("Detach"),
            Self::ProbeAgentInput { .. } => f.write_str("ProbeAgentInput"),
        }
    }
}

impl fmt::Debug for HostFrame {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Output(b) => write!(f, "Output({} bytes)", b.len()),
            Self::ShellCommandPasted(accepted) => write!(f, "ShellCommandPasted({accepted})"),
            Self::Restore(b) => write!(f, "Restore({} bytes)", b.len()),
            Self::History(b) => write!(f, "History({} bytes)", b.len()),
            Self::Size { cols, rows } => write!(f, "Size({cols}x{rows})"),
            Self::Exited { code } => write!(f, "Exited({code})"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn client_frames_round_trip() {
        let cases = vec![
            ClientFrame::Input(b"ls -la\r".to_vec()),
            ClientFrame::Input(Vec::new()),
            ClientFrame::PasteShellCommand(b"echo first\necho second".to_vec()),
            ClientFrame::Resize {
                cols: 200,
                rows: 51,
            },
            ClientFrame::Detach,
            ClientFrame::ProbeAgentInput { nonce: [0xa5; 16] },
        ];
        for want in cases {
            let bytes = want.to_bytes();
            let (got, n) = ClientFrame::decode(&bytes).unwrap().unwrap();
            assert_eq!(got, want);
            assert_eq!(n, bytes.len(), "{want:?} 没把缓冲区消费干净");
        }
    }

    #[test]
    fn host_frames_round_trip() {
        let cases = vec![
            HostFrame::Output(b"\x1b[2J".to_vec()),
            HostFrame::ShellCommandPasted(true),
            HostFrame::ShellCommandPasted(false),
            HostFrame::Restore(b"\x1b[H\x1b[2Jhello".to_vec()),
            HostFrame::History(b"old line\r\n".to_vec()),
            HostFrame::Size { cols: 80, rows: 24 },
            HostFrame::Exited { code: -1 },
            HostFrame::Exited { code: 0 },
        ];
        for want in cases {
            let bytes = want.to_bytes();
            let (got, n) = HostFrame::decode(&bytes).unwrap().unwrap();
            assert_eq!(got, want);
            assert_eq!(n, bytes.len());
        }
    }

    #[test]
    fn a_partial_frame_asks_for_more_instead_of_failing() {
        let bytes = ClientFrame::Input(b"abcdef".to_vec()).to_bytes();
        for cut in 0..bytes.len() {
            assert_eq!(
                ClientFrame::decode(&bytes[..cut]).unwrap(),
                None,
                "截断到 {cut} 字节时不该解出帧"
            );
        }
        assert!(ClientFrame::decode(&bytes).unwrap().is_some());
    }

    #[test]
    fn several_frames_decode_one_by_one_from_a_stream() {
        let mut stream = Vec::new();
        ClientFrame::Input(b"a".to_vec()).encode(&mut stream);
        ClientFrame::Resize { cols: 80, rows: 24 }.encode(&mut stream);
        ClientFrame::Detach.encode(&mut stream);

        let mut rest = &stream[..];
        let mut got = Vec::new();
        while let Some((frame, n)) = ClientFrame::decode(rest).unwrap() {
            got.push(frame);
            rest = &rest[n..];
        }
        assert!(rest.is_empty());
        assert_eq!(
            got,
            vec![
                ClientFrame::Input(b"a".to_vec()),
                ClientFrame::Resize { cols: 80, rows: 24 },
                ClientFrame::Detach,
            ]
        );
    }

    #[test]
    fn a_bogus_length_is_refused_before_we_allocate() {
        let mut bytes = vec![T_INPUT];
        bytes.extend_from_slice(&(u32::MAX).to_be_bytes());
        assert_eq!(
            ClientFrame::decode(&bytes),
            Err(FrameError::TooLarge {
                got: u32::MAX as usize,
                limit: MAX_INPUT_PAYLOAD,
            })
        );
    }

    #[test]
    fn attachment_input_can_exceed_the_output_frame_limit() {
        let mut payload = serde_json::to_vec(&serde_json::json!({
            "type": "prompt", "images": [{"name": "large.png", "mime": "image/png",
                "base64": "A".repeat(3_200_000usize.div_ceil(3) * 4)}]
        }))
        .unwrap();
        payload.push(b'\n');
        assert!(payload.len() > MAX_PAYLOAD);
        let frame = ClientFrame::Input(payload);
        let bytes = frame.to_bytes();
        for cut in [HEADER, MAX_PAYLOAD, bytes.len() - 1] {
            assert_eq!(ClientFrame::decode(&bytes[..cut]).unwrap(), None);
        }
        assert_eq!(
            ClientFrame::decode(&bytes).unwrap(),
            Some((frame, bytes.len()))
        );
    }

    #[test]
    fn larger_limit_is_bounded_and_only_applies_to_client_input() {
        let mut header = vec![T_INPUT];
        header.extend_from_slice(&(MAX_INPUT_PAYLOAD as u32).to_be_bytes());
        assert_eq!(ClientFrame::decode(&header).unwrap(), None);
        header[1..].copy_from_slice(&((MAX_INPUT_PAYLOAD + 1) as u32).to_be_bytes());
        assert_eq!(
            ClientFrame::decode(&header),
            Err(FrameError::TooLarge {
                got: MAX_INPUT_PAYLOAD + 1,
                limit: MAX_INPUT_PAYLOAD,
            })
        );
        header[1..].copy_from_slice(&((MAX_PAYLOAD + 1) as u32).to_be_bytes());
        for tag in [T_RESIZE, T_DETACH, 0x7f] {
            header[0] = tag;
            assert_eq!(
                ClientFrame::decode(&header),
                Err(FrameError::TooLarge {
                    got: MAX_PAYLOAD + 1,
                    limit: MAX_PAYLOAD,
                })
            );
        }
        for tag in [T_OUTPUT, T_RESTORE, T_HISTORY] {
            header[0] = tag;
            assert_eq!(
                HostFrame::decode(&header),
                Err(FrameError::TooLarge {
                    got: MAX_PAYLOAD + 1,
                    limit: MAX_PAYLOAD,
                })
            );
        }
    }

    #[test]
    fn unknown_tags_and_malformed_payloads_are_reported_precisely() {
        let mut bytes = vec![0x7f];
        bytes.extend_from_slice(&0u32.to_be_bytes());
        assert_eq!(
            ClientFrame::decode(&bytes),
            Err(FrameError::UnknownTag(0x7f))
        );

        let mut short = vec![T_RESIZE];
        short.extend_from_slice(&2u32.to_be_bytes());
        short.extend_from_slice(&[0, 80]);
        assert_eq!(
            ClientFrame::decode(&short),
            Err(FrameError::BadPayload {
                tag: "Resize",
                want: 4,
                got: 2
            })
        );
    }

    /// See `app/Tests/TexoCoreTests/AttachProtocolTests.swift`.
    ///
    ///
    #[test]
    fn the_wire_format_matches_the_golden_bytes_the_swift_client_reads() {
        let frames = [
            HostFrame::Size {
                cols: 120,
                rows: 40,
            },
            HostFrame::History(b"scrolled off\r\n".to_vec()),
            HostFrame::Restore(b"\x1b[H\x1b[2Jrestored".to_vec()),
            HostFrame::Output(b"hello\r\n".to_vec()),
            HostFrame::Exited { code: -1 },
        ];
        let mut encoded = Vec::new();
        for f in &frames {
            f.encode(&mut encoded);
        }

        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../app/Tests/TexoCoreTests/Fixtures/host-frames.bin");

        if std::env::var_os("TEXO_UPDATE_GOLDEN").is_some() {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, &encoded).unwrap();
            return;
        }

        let golden = std::fs::read(&path).unwrap_or_else(|e| {
            panic!(
                "读不到 {}（{e}）。第一次生成：TEXO_UPDATE_GOLDEN=1 cargo test -p texo-proto",
                path.display()
            )
        });
        assert_eq!(
            encoded, golden,
            "线格式变了。确认这是有意的，然后 TEXO_UPDATE_GOLDEN=1 重新生成，\
             并同步改 Swift 侧的期望值"
        );
    }

    #[test]
    fn the_two_directions_do_not_share_tag_numbers() {
        let client = [T_INPUT, T_RESIZE, T_DETACH, T_PROBE_AGENT_INPUT];
        let host = [T_OUTPUT, T_RESTORE, T_SIZE, T_EXITED];
        for c in client {
            assert!(!host.contains(&c), "tag 0x{c:02x} 两边都用了");
        }
    }
}
