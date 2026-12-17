//! Shared encrypted relay framing and WebRTC DataChannel P2P transport
//! used by both `texo-cli` (Mac/Linux) and Android (via `texo-layout` JNI bridge).
pub mod ffi;
pub mod p2p;
pub mod relay_crypto;
pub mod route_policy;
