//! Panic-safe C ABI for Android JNI (and host JVM tests) to share Rust
//! `relay_crypto` and `webrtc-rs` DataChannel P2P transport with `texo-cli`.
use std::{
    collections::HashMap,
    ffi::{CString, c_char},
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicU64, Ordering},
    },
};

use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream, ReadHalf, WriteHalf};
use tokio::sync::watch;
use webrtc::data_channel::DataChannel;
use webrtc::peer_connection::RTCSessionDescription;

use crate::{
    p2p::{AbortTask, Peer},
    relay_crypto::{Opener, Sealer, Session},
};

fn runtime() -> &'static tokio::runtime::Runtime {
    static RT: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("texo-transport")
            .build()
            .expect("texo-transport tokio runtime")
    })
}

static NEXT_HANDLE: AtomicU64 = AtomicU64::new(1);

fn next_id() -> u64 {
    NEXT_HANDLE.fetch_add(1, Ordering::Relaxed)
}

struct RelayHandle {
    sealer: Mutex<Sealer>,
    opener: Mutex<Opener>,
}

fn relay_table() -> &'static Mutex<HashMap<u64, Arc<RelayHandle>>> {
    static TABLE: OnceLock<Mutex<HashMap<u64, Arc<RelayHandle>>>> = OnceLock::new();
    TABLE.get_or_init(|| Mutex::new(HashMap::new()))
}

struct P2pHandle {
    peer: tokio::sync::Mutex<Option<Peer>>,
    dc: tokio::sync::Mutex<Option<Arc<dyn DataChannel>>>,
    reader: tokio::sync::Mutex<Option<ReadHalf<DuplexStream>>>,
    writer: tokio::sync::Mutex<Option<WriteHalf<DuplexStream>>>,
    bridge: Mutex<Option<AbortTask>>,
    closed_tx: watch::Sender<bool>,
    closed_rx: watch::Receiver<bool>,
    error: Mutex<Option<String>>,
}

fn p2p_table() -> &'static Mutex<HashMap<u64, Arc<P2pHandle>>> {
    static TABLE: OnceLock<Mutex<HashMap<u64, Arc<P2pHandle>>>> = OnceLock::new();
    TABLE.get_or_init(|| Mutex::new(HashMap::new()))
}

unsafe fn set_error(err_out: *mut *mut c_char, msg: &str) {
    if !err_out.is_null() {
        let clean = msg.replace('\0', " ");
        if let Ok(cs) = CString::new(clean) {
            unsafe { *err_out = cs.into_raw() };
        }
    }
}

unsafe fn set_bytes(out_ptr: *mut *mut u8, out_len: *mut usize, mut data: Vec<u8>) {
    data.shrink_to_fit();
    let len = data.len();
    let ptr = if len == 0 {
        std::ptr::null_mut()
    } else {
        let p = data.as_mut_ptr();
        std::mem::forget(data);
        p
    };
    unsafe {
        *out_ptr = ptr;
        *out_len = len;
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_transport_free_bytes(ptr: *mut u8, len: usize) {
    if !ptr.is_null() && len > 0 {
        drop(unsafe { Vec::from_raw_parts(ptr, len, len) });
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_transport_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(unsafe { CString::from_raw(ptr) });
    }
}

// ── RelayCrypto C ABI ───────────────────────────────────────────────────────

#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_relay_session_new(
    key_ptr: *const u8,
    key_len: usize,
    epoch_ptr: *const u8,
    epoch_len: usize,
    is_client: u8,
    err_out: *mut *mut c_char,
) -> u64 {
    std::panic::catch_unwind(|| {
        if key_ptr.is_null() || key_len != 32 || epoch_ptr.is_null() || epoch_len == 0 {
            unsafe { set_error(err_out, "invalid relay session key or epoch") };
            return 0;
        }
        let key: [u8; 32] = match unsafe { std::slice::from_raw_parts(key_ptr, key_len) }.try_into()
        {
            Ok(k) => k,
            Err(_) => {
                unsafe { set_error(err_out, "invalid channel key length") };
                return 0;
            }
        };
        let epoch = unsafe { std::slice::from_raw_parts(epoch_ptr, epoch_len) };
        let (sealer, opener) = Session::new(&key, epoch, is_client != 0).split();
        let id = next_id();
        relay_table().lock().unwrap().insert(
            id,
            Arc::new(RelayHandle {
                sealer: Mutex::new(sealer),
                opener: Mutex::new(opener),
            }),
        );
        id
    })
    .unwrap_or(0)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_relay_session_seal(
    handle: u64,
    plain_ptr: *const u8,
    plain_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
    err_out: *mut *mut c_char,
) -> i32 {
    std::panic::catch_unwind(|| {
        if out_ptr.is_null() || out_len.is_null() || (plain_len > 0 && plain_ptr.is_null()) {
            unsafe { set_error(err_out, "invalid seal arguments") };
            return -1;
        }
        let Some(entry) = relay_table().lock().unwrap().get(&handle).cloned() else {
            unsafe { set_error(err_out, "relay session handle closed") };
            return -1;
        };
        let plain = if plain_len == 0 {
            &[][..]
        } else {
            unsafe { std::slice::from_raw_parts(plain_ptr, plain_len) }
        };
        match entry.sealer.lock().unwrap().seal(plain) {
            Ok(sealed) => {
                unsafe { set_bytes(out_ptr, out_len, sealed) };
                0
            }
            Err(e) => {
                unsafe { set_error(err_out, &e.to_string()) };
                -1
            }
        }
    })
    .unwrap_or(-1)
}

/// Returns: `1` = decoded record, `0` = need more bytes, `-1` = error.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_relay_session_open(
    handle: u64,
    buf_ptr: *const u8,
    buf_len: usize,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
    consumed_out: *mut usize,
    err_out: *mut *mut c_char,
) -> i32 {
    std::panic::catch_unwind(|| {
        if out_ptr.is_null()
            || out_len.is_null()
            || consumed_out.is_null()
            || (buf_len > 0 && buf_ptr.is_null())
        {
            unsafe { set_error(err_out, "invalid open arguments") };
            return -1;
        }
        let Some(entry) = relay_table().lock().unwrap().get(&handle).cloned() else {
            unsafe { set_error(err_out, "relay session handle closed") };
            return -1;
        };
        let buf = if buf_len == 0 {
            &[][..]
        } else {
            unsafe { std::slice::from_raw_parts(buf_ptr, buf_len) }
        };
        match entry.opener.lock().unwrap().open(buf) {
            Ok(Some((plain, used))) => {
                unsafe {
                    set_bytes(out_ptr, out_len, plain);
                    *consumed_out = used;
                }
                1
            }
            Ok(None) => 0,
            Err(e) => {
                unsafe { set_error(err_out, &e.to_string()) };
                -1
            }
        }
    })
    .unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_relay_session_free(handle: u64) {
    let _ = std::panic::catch_unwind(|| {
        relay_table().lock().unwrap().remove(&handle);
    });
}

// ── WebRTC DataChannel P2P C ABI ────────────────────────────────────────────

#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_p2p_peer_new(
    stun_json_ptr: *const u8,
    stun_json_len: usize,
    err_out: *mut *mut c_char,
) -> u64 {
    std::panic::catch_unwind(|| {
        let stun: Vec<String> = if stun_json_ptr.is_null() || stun_json_len == 0 {
            Vec::new()
        } else {
            let bytes = unsafe { std::slice::from_raw_parts(stun_json_ptr, stun_json_len) };
            match serde_json::from_slice(bytes) {
                Ok(v) => v,
                Err(e) => {
                    unsafe { set_error(err_out, &format!("invalid STUN list: {e}")) };
                    return 0;
                }
            }
        };
        let peer = match runtime().block_on(Peer::new_for_attempt(stun, 0)) {
            Ok(p) => p,
            Err(e) => {
                unsafe { set_error(err_out, &e.to_string()) };
                return 0;
            }
        };
        let (closed_tx, closed_rx) = watch::channel(false);
        let id = next_id();
        p2p_table().lock().unwrap().insert(
            id,
            Arc::new(P2pHandle {
                peer: tokio::sync::Mutex::new(Some(peer)),
                dc: tokio::sync::Mutex::new(None),
                reader: tokio::sync::Mutex::new(None),
                writer: tokio::sync::Mutex::new(None),
                bridge: Mutex::new(None),
                closed_tx,
                closed_rx,
                error: Mutex::new(None),
            }),
        );
        id
    })
    .unwrap_or(0)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_p2p_peer_offer(
    handle: u64,
    out_ptr: *mut *mut u8,
    out_len: *mut usize,
    err_out: *mut *mut c_char,
) -> i32 {
    std::panic::catch_unwind(|| {
        if out_ptr.is_null() || out_len.is_null() {
            unsafe { set_error(err_out, "invalid offer output pointer") };
            return -1;
        }
        let Some(entry) = p2p_table().lock().unwrap().get(&handle).cloned() else {
            unsafe { set_error(err_out, "P2P peer closed") };
            return -1;
        };
        let result = runtime().block_on(async {
            let mut peer_guard = entry.peer.lock().await;
            let Some(peer) = peer_guard.as_mut() else {
                anyhow::bail!("P2P peer closed");
            };
            let (desc, dc) = peer.offer().await?;
            *entry.dc.lock().await = Some(dc);
            let bytes = serde_json::to_vec(&desc)?;
            Ok::<Vec<u8>, anyhow::Error>(bytes)
        });
        match result {
            Ok(bytes) => {
                unsafe { set_bytes(out_ptr, out_len, bytes) };
                0
            }
            Err(e) => {
                unsafe { set_error(err_out, &e.to_string()) };
                -1
            }
        }
    })
    .unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_p2p_peer_answer(
    handle: u64,
    answer_ptr: *const u8,
    answer_len: usize,
    err_out: *mut *mut c_char,
) -> i32 {
    std::panic::catch_unwind(|| {
        if answer_ptr.is_null() || answer_len == 0 {
            unsafe { set_error(err_out, "P2P answer is empty") };
            return -1;
        }
        let Some(entry) = p2p_table().lock().unwrap().get(&handle).cloned() else {
            unsafe { set_error(err_out, "P2P peer closed") };
            return -1;
        };
        let bytes = unsafe { std::slice::from_raw_parts(answer_ptr, answer_len) };
        let desc: RTCSessionDescription = match serde_json::from_slice(bytes) {
            Ok(d) => d,
            Err(e) => {
                unsafe { set_error(err_out, &format!("P2P answer 不合法: {e}")) };
                return -1;
            }
        };
        let result = runtime().block_on(async {
            let peer_guard = entry.peer.lock().await;
            let Some(peer) = peer_guard.as_ref() else {
                anyhow::bail!("P2P peer closed");
            };
            peer.answer(desc).await
        });
        match result {
            Ok(()) => 0,
            Err(e) => {
                unsafe { set_error(err_out, &e.to_string()) };
                -1
            }
        }
    })
    .unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_p2p_peer_open(handle: u64, err_out: *mut *mut c_char) -> i32 {
    std::panic::catch_unwind(|| {
        let Some(entry) = p2p_table().lock().unwrap().get(&handle).cloned() else {
            unsafe { set_error(err_out, "P2P peer closed") };
            return -1;
        };
        let result = runtime().block_on(async {
            let dc = entry
                .dc
                .lock()
                .await
                .take()
                .ok_or_else(|| anyhow::anyhow!("offer must be called before open"))?;
            let peer_guard = entry.peer.lock().await;
            let Some(peer) = peer_guard.as_ref() else {
                anyhow::bail!("P2P peer closed");
            };
            let (stream, task) = peer.stream(dc).await?;
            let (read_half, write_half) = tokio::io::split(stream);
            *entry.reader.lock().await = Some(read_half);
            *entry.writer.lock().await = Some(write_half);
            let watcher_entry = entry.clone();
            let watched = tokio::spawn(async move {
                let res = task.await;
                let failure = match res {
                    Ok(Ok(())) => None,
                    Ok(Err(e)) => Some(e.to_string()),
                    Err(e) => Some(format!("P2P 转发任务异常: {e}")),
                };
                if let Some(msg) = failure {
                    let mut slot = watcher_entry.error.lock().unwrap();
                    if slot.is_none() {
                        *slot = Some(msg);
                    }
                }
                let _ = watcher_entry.closed_tx.send(true);
                Ok(())
            });
            *entry.bridge.lock().unwrap() = Some(AbortTask(watched));
            Ok::<(), anyhow::Error>(())
        });
        match result {
            Ok(()) => 0,
            Err(e) => {
                unsafe { set_error(err_out, &e.to_string()) };
                -1
            }
        }
    })
    .unwrap_or(-1)
}

/// Returns: `> 0` bytes read, `0` clean EOF, `-1` error.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_p2p_peer_read(
    handle: u64,
    buf_ptr: *mut u8,
    buf_len: usize,
    err_out: *mut *mut c_char,
) -> i32 {
    std::panic::catch_unwind(|| {
        if buf_ptr.is_null() || buf_len == 0 {
            return 0;
        }
        let Some(entry) = p2p_table().lock().unwrap().get(&handle).cloned() else {
            return 0;
        };
        let cap = buf_len.min(64 * 1024);
        let mut tmp = vec![0u8; cap];
        let mut closed = entry.closed_rx.clone();
        let res = runtime().block_on(async {
            let mut reader_guard = entry.reader.lock().await;
            let Some(reader) = reader_guard.as_mut() else {
                return Ok::<usize, anyhow::Error>(0);
            };
            tokio::select! {
                n = reader.read(&mut tmp) => Ok(n?),
                _ = closed.wait_for(|v| *v) => {
                    // Drain any already-buffered data before reporting EOF/error.
                    match tokio::time::timeout(std::time::Duration::from_millis(5), reader.read(&mut tmp)).await {
                        Ok(Ok(n)) if n > 0 => Ok(n),
                        _ => {
                            if let Some(msg) = entry.error.lock().unwrap().clone() {
                                anyhow::bail!(msg);
                            }
                            Ok(0)
                        }
                    }
                }
            }
        });
        match res {
            Ok(0) => {
                if let Some(msg) = entry.error.lock().unwrap().clone() {
                    unsafe { set_error(err_out, &msg) };
                    return -1;
                }
                0
            }
            Ok(n) => {
                unsafe { std::ptr::copy_nonoverlapping(tmp.as_ptr(), buf_ptr, n) };
                n as i32
            }
            Err(e) => {
                unsafe { set_error(err_out, &e.to_string()) };
                -1
            }
        }
    })
    .unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_p2p_peer_write(
    handle: u64,
    buf_ptr: *const u8,
    buf_len: usize,
    err_out: *mut *mut c_char,
) -> i32 {
    std::panic::catch_unwind(|| {
        if buf_len == 0 {
            return 0;
        }
        if buf_ptr.is_null() {
            unsafe { set_error(err_out, "invalid write buffer") };
            return -1;
        }
        let Some(entry) = p2p_table().lock().unwrap().get(&handle).cloned() else {
            unsafe { set_error(err_out, "P2P 连接已关闭") };
            return -1;
        };
        let data = unsafe { std::slice::from_raw_parts(buf_ptr, buf_len) }.to_vec();
        let mut closed = entry.closed_rx.clone();
        let res = runtime().block_on(async {
            if *closed.borrow() {
                if let Some(msg) = entry.error.lock().unwrap().clone() {
                    anyhow::bail!(msg);
                }
                anyhow::bail!("P2P 连接已关闭");
            }
            let mut writer_guard = entry.writer.lock().await;
            let Some(writer) = writer_guard.as_mut() else {
                anyhow::bail!("P2P 连接已关闭");
            };
            tokio::select! {
                r = writer.write_all(&data) => { r?; Ok(()) }
                _ = closed.wait_for(|v| *v) => {
                    if let Some(msg) = entry.error.lock().unwrap().clone() {
                        anyhow::bail!(msg);
                    }
                    anyhow::bail!("P2P 连接已关闭");
                }
            }
        });
        match res {
            Ok(()) => 0,
            Err(e) => {
                unsafe { set_error(err_out, &e.to_string()) };
                -1
            }
        }
    })
    .unwrap_or(-1)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn texo_p2p_peer_close(handle: u64) {
    let _ = std::panic::catch_unwind(|| {
        if let Some(entry) = p2p_table().lock().unwrap().remove(&handle) {
            let _ = entry.closed_tx.send(true);
            entry.bridge.lock().unwrap().take();
            runtime().spawn(async move {
                entry.reader.lock().await.take();
                entry.writer.lock().await.take();
                entry.dc.lock().await.take();
                entry.peer.lock().await.take();
            });
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::p2p::stun_servers;

    #[test]
    fn relay_session_ffi_round_trips() {
        let key = crate::relay_crypto::channel_key(&[0x5Au8; 32], "core");
        let epoch = [0x11u8; 16];
        unsafe {
            let mut err: *mut c_char = std::ptr::null_mut();
            let client = texo_relay_session_new(key.as_ptr(), 32, epoch.as_ptr(), 16, 1, &mut err);
            let server = texo_relay_session_new(key.as_ptr(), 32, epoch.as_ptr(), 16, 0, &mut err);
            assert_ne!(client, 0);
            assert_ne!(server, 0);

            let msg = b"hello shared ffi relay";
            let mut sealed_ptr: *mut u8 = std::ptr::null_mut();
            let mut sealed_len: usize = 0;
            assert_eq!(
                texo_relay_session_seal(client, msg.as_ptr(), msg.len(), &mut sealed_ptr, &mut sealed_len, &mut err),
                0
            );
            let sealed = std::slice::from_raw_parts(sealed_ptr, sealed_len).to_vec();
            texo_transport_free_bytes(sealed_ptr, sealed_len);

            let mut plain_ptr: *mut u8 = std::ptr::null_mut();
            let mut plain_len: usize = 0;
            let mut consumed: usize = 0;
            assert_eq!(
                texo_relay_session_open(
                    server,
                    sealed.as_ptr(),
                    sealed.len(),
                    &mut plain_ptr,
                    &mut plain_len,
                    &mut consumed,
                    &mut err
                ),
                1
            );
            assert_eq!(consumed, sealed.len());
            assert_eq!(std::slice::from_raw_parts(plain_ptr, plain_len), msg);
            texo_transport_free_bytes(plain_ptr, plain_len);

            texo_relay_session_free(client);
            texo_relay_session_free(server);
        }
    }

    #[test]
    fn stun_server_resolution_matches_policy() {
        assert_eq!(
            stun_servers("https://sync.example.org"),
            vec!["stun:sync.example.org:3478"]
        );
        assert!(stun_servers("http://127.0.0.1:8080").is_empty());
        assert_eq!(
            stun_servers("https://sync.example.com:8443/api"),
            vec!["stun:sync.example.com:3478"]
        );
    }
}
