//! End-to-end encryption for account relay channels.
//! Shared by `texo-cli` (Mac/Linux) and Android JNI.
use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use anyhow::{Result, bail};

/// HKDF salt for per-host relay channel key.
pub const CHANNEL_SALT: &[u8] = b"texo-relay/v1";

/// Maximum plaintext bytes per record (4 MiB).
pub const MAX_RECORD: usize = 4 * 1024 * 1024;

/// Handshake random epoch length.
pub const EPOCH_LEN: usize = 16;

/// Derive a host-scoped relay channel key from the account vault key.
pub fn channel_key(vault_key: &[u8], name: &str) -> [u8; 32] {
    let hk = hkdf::Hkdf::<sha2::Sha256>::new(Some(CHANNEL_SALT), vault_key);
    let mut out = [0u8; 32];
    hk.expand(name.as_bytes(), &mut out)
        .expect("32 bytes within HKDF output limit");
    out
}

pub struct Session {
    send: Sealer,
    recv: Opener,
}

pub struct Sealer {
    cipher: Aes256Gcm,
    counter: u64,
}

pub struct Opener {
    cipher: Aes256Gcm,
    counter: u64,
}

impl Session {
    pub fn new(channel_key: &[u8; 32], epoch: &[u8], client: bool) -> Self {
        let hk = hkdf::Hkdf::<sha2::Sha256>::new(Some(epoch), channel_key);
        let derive = |info: &[u8]| {
            let mut k = [0u8; 32];
            hk.expand(info, &mut k).expect("32 bytes within HKDF limit");
            Aes256Gcm::new_from_slice(&k).expect("32-byte AES-256 key")
        };
        let c2s = derive(b"c2s");
        let s2c = derive(b"s2c");
        let (send, recv) = if client { (c2s, s2c) } else { (s2c, c2s) };
        Self {
            send: Sealer {
                cipher: send,
                counter: 0,
            },
            recv: Opener {
                cipher: recv,
                counter: 0,
            },
        }
    }

    pub fn split(self) -> (Sealer, Opener) {
        (self.send, self.recv)
    }

    pub fn seal(&mut self, plain: &[u8]) -> Result<Vec<u8>> {
        self.send.seal(plain)
    }

    pub fn open(&mut self, buf: &[u8]) -> Result<Option<(Vec<u8>, usize)>> {
        self.recv.open(buf)
    }
}

fn nonce(counter: u64) -> [u8; 12] {
    let mut n = [0u8; 12];
    n[4..].copy_from_slice(&counter.to_be_bytes());
    n
}

impl Sealer {
    pub fn seal(&mut self, plain: &[u8]) -> Result<Vec<u8>> {
        if plain.len() > MAX_RECORD {
            bail!("Record is {} bytes, exceeding the limit", plain.len());
        }
        let n = nonce(self.counter);
        let aad = self.counter.to_be_bytes();
        let sealed = self
            .cipher
            .encrypt(
                Nonce::from_slice(&n),
                Payload {
                    msg: plain,
                    aad: &aad,
                },
            )
            .map_err(|_| anyhow::anyhow!("Encryption failed"))?;
        self.counter += 1;
        let mut out = Vec::with_capacity(4 + sealed.len());
        out.extend_from_slice(&(sealed.len() as u32).to_be_bytes());
        out.extend_from_slice(&sealed);
        Ok(out)
    }
}

impl Opener {
    pub fn open(&mut self, buf: &[u8]) -> Result<Option<(Vec<u8>, usize)>> {
        if buf.len() < 4 {
            return Ok(None);
        }
        let len = u32::from_be_bytes([buf[0], buf[1], buf[2], buf[3]]) as usize;
        if len > MAX_RECORD + 16 {
            bail!("Record length {len} exceeds the limit");
        }
        if buf.len() < 4 + len {
            return Ok(None);
        }
        let n = nonce(self.counter);
        let aad = self.counter.to_be_bytes();
        let plain = self
            .cipher
            .decrypt(
                Nonce::from_slice(&n),
                Payload {
                    msg: &buf[4..4 + len],
                    aad: &aad,
                },
            )
            .map_err(|_| anyhow::anyhow!("Cannot decrypt this record; incorrect key or modified bytes"))?;
        self.counter += 1;
        Ok(Some((plain, 4 + len)))
    }
}
