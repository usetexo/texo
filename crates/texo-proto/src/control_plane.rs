//! Additive, versioned control-plane envelopes.
use serde::{Deserialize, Serialize};
use serde_json::Value;

pub const HOST_EXCLUDED: &str =
    concat!(env!("TEXO_EXCLUDED_HOST_LABEL"), " excluded from execution");
pub const HOST_DISPATCH_DENIED: &str = concat!(
    env!("TEXO_EXCLUDED_HOST_LABEL"),
    " is excluded from execution"
);

#[cfg(texo_internal)]
pub fn execution_host_excluded(host: &str) -> bool {
    use sha2::{Digest, Sha256};
    let name = host.to_ascii_lowercase();
    let digest = Sha256::digest(name.trim_end_matches(".local"));
    include_bytes!(concat!(env!("OUT_DIR"), "/excluded-hosts.bin"))
        .chunks_exact(digest.len())
        .any(|excluded| excluded == &digest[..])
}

#[cfg(not(texo_internal))]
pub fn execution_host_excluded(_host: &str) -> bool {
    false
}

pub const CONTROL_LIMIT: usize = 64 * 1024;
pub const fn v1() -> u8 {
    1
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ControlPlaneQuery {
    #[serde(default = "v1")]
    pub v: u8,
    pub op: String,
    #[serde(default)]
    pub args: Value,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct ControlPlaneCommand {
    #[serde(default = "v1")]
    pub v: u8,
    pub request_id: String,
    pub op: String,
    #[serde(default)]
    pub args: Value,
}
pub fn valid_id(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 128
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._:-".contains(&b))
}
#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(texo_internal)]
    #[test]
    fn execution_host_policy_matches_only_reserved_aliases() {
        assert!(
            std::path::Path::new(concat!(env!("OUT_DIR"), "/excluded-hosts.bin")).is_file(),
            "internal build must generate excluded-hosts.bin"
        );
        for host in ["build-host", "build-host-alt"] {
            assert!(execution_host_excluded(host), "{host}");
            let upper = host.to_ascii_uppercase();
            assert!(execution_host_excluded(&format!("{upper}.local")));
            assert!(execution_host_excluded(&format!("{upper}.LOCAL.local")));
        }
        for host in ["", "build-host.example", "worker-build-host-alt", "build-host-alt."] {
            assert!(!execution_host_excluded(host), "{host}");
        }
    }

    #[cfg(not(texo_internal))]
    #[test]
    fn external_edition_never_excludes_any_host_or_generates_host_hashes() {
        assert!(
            !std::path::Path::new(concat!(env!("OUT_DIR"), "/excluded-hosts.bin")).exists(),
            "external build must not generate excluded-hosts.bin"
        );
        for host in ["build-host", "build-host-alt"] {
            assert!(!execution_host_excluded(host), "{host}");
            let upper = host.to_ascii_uppercase();
            assert!(!execution_host_excluded(&format!("{upper}.local")));
            assert!(!execution_host_excluded(&format!("{upper}.LOCAL.local")));
        }
        for host in ["", "build-host.example", "worker-build-host-alt", "build-host-alt."] {
            assert!(!execution_host_excluded(host), "{host}");
        }
    }

    #[test]
    fn only_internal_diagnostics_name_the_host() {
        if cfg!(texo_internal) {
            assert_eq!(HOST_EXCLUDED, "build-host excluded from execution");
            assert_eq!(HOST_DISPATCH_DENIED, "build-host is excluded from execution");
        } else {
            assert_eq!(HOST_EXCLUDED, "This host excluded from execution");
            assert_eq!(HOST_DISPATCH_DENIED, "This host is excluded from execution");
        }
    }

    #[test]
    fn defaults_and_wire_roundtrip() {
        let q: ControlPlaneQuery = serde_json::from_str(r#"{"op":"task.list"}"#).unwrap();
        assert_eq!(q.v, 1);
        assert!(q.args.is_null());
        let r = crate::broker::Request::ControlPlaneQuery { query: q };
        let s = serde_json::to_value(&r).unwrap();
        let rr: crate::broker::Request = serde_json::from_value(s.clone()).unwrap();
        assert_eq!(serde_json::to_value(rr).unwrap(), s);

        let cmd = ControlPlaneCommand {
            v: 1,
            request_id: "req-1".into(),
            op: "task.create".into(),
            args: serde_json::json!({"title":"t","prompt":"p"}),
        };
        let req = crate::broker::Request::ControlPlaneCommand { command: cmd };
        let req_v = serde_json::to_value(&req).unwrap();
        assert_eq!(req_v["req"], "control_plane_command");
        let rep = crate::broker::Response::ControlPlaneReply {
            reply: serde_json::json!({"ok":true}),
        };
        assert_eq!(serde_json::to_value(&rep).unwrap()["res"], "control_plane_reply");
        let ev = crate::broker::Event::ControlPlaneChanged {
            scope: "control_plane".into(),
            seq: 7,
        };
        assert_eq!(serde_json::to_value(&ev).unwrap()["event"], "control_plane_changed");
        // Verify legacy wire variants still decode with unchanged tags.
        let legacy: crate::broker::Request =
            serde_json::from_str(r#"{"req":"list_sessions","include_archived":false}"#).unwrap();
        assert_eq!(
            serde_json::to_value(legacy).unwrap()["req"],
            "list_sessions"
        );
    }
}
