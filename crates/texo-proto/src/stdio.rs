
pub const T_REQ: u8 = 0x01;
pub const T_OPEN: u8 = 0x02;
pub const T_DATA_IN: u8 = 0x03;
pub const T_CLOSE: u8 = 0x04;

pub const T_RES: u8 = 0x81;
pub const T_DATA_OUT: u8 = 0x82;
pub const T_END: u8 = 0x83;

pub const MAX_PAYLOAD: usize = 4 * 1024 * 1024;

/// Bind a local request socket to the exact account configuration loaded by its
/// authenticated transport. This digest is not a replacement for Unix permissions.
pub fn access_scope(configuration: &[u8]) -> String {
    use sha2::Digest;
    sha2::Sha256::digest(configuration)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// Small, idempotent queries eligible for tunnel reuse and one fresh fallback.
/// Large file bodies stay on their own connection, avoiding shared-stream stalls.
pub fn reusable_query(path: &str) -> bool {
    matches!(path, "/remote-info" | "/version") || path.starts_with("/fsread?")
}

#[derive(Debug, thiserror::Error)]
pub enum FrameError {
    #[error("Payload is {0} bytes, exceeding the {MAX_PAYLOAD} byte limit")]
    TooLarge(usize),
}

pub fn encode(id: u32, tag: u8, payload: &[u8]) -> Vec<u8> {
    let mut v = Vec::with_capacity(payload.len() + 9);
    v.extend_from_slice(&id.to_be_bytes());
    v.push(tag);
    v.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    v.extend_from_slice(payload);
    v
}

#[allow(clippy::type_complexity)]
pub fn decode(buf: &[u8]) -> Result<Option<(u32, u8, Vec<u8>, usize)>, FrameError> {
    const HEADER: usize = 4 + 1 + 4;
    if buf.len() < HEADER {
        return Ok(None);
    }
    let id = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]);
    let tag = buf[4];
    let len = u32::from_be_bytes([buf[5], buf[6], buf[7], buf[8]]) as usize;
    if len > MAX_PAYLOAD {
        return Err(FrameError::TooLarge(len));
    }
    if buf.len() < HEADER + len {
        return Ok(None);
    }
    Ok(Some((
        id,
        tag,
        buf[HEADER..HEADER + len].to_vec(),
        HEADER + len,
    )))
}
