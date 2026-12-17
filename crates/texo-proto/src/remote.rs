//!
//!

use std::collections::HashMap;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

///
pub const MAX_REMOTE_NAME: usize = 16;

/// Local display-only projection of the account vault. Never use labels to resolve a connection.
#[derive(Default)]
pub struct RemoteLabels {
    names: HashMap<String, String>,
    has_relay_keys: bool,
}

impl RemoteLabels {
    pub fn load() -> Self {
        let root = crate::paths::root();
        let mut labels = Self::load_in(&root);
        // A locally configured connection can have a short name absent from the vault.
        if !labels.names.is_empty()
            && let Ok(bytes) = std::fs::read(root.join("remotes.json"))
            && let Ok(file) = serde_json::from_slice::<RemoteFile>(&bytes)
        {
            // Resolve against the original vault, independently of config order.
            let aliases: Vec<_> = file
                .remotes
                .iter()
                .filter_map(|spec| {
                    let label = labels.for_spec(spec).unwrap_or(&spec.name);
                    (labels.lookup(&spec.name) != Some(label))
                        .then(|| (spec.name.clone(), label.to_owned()))
                })
                .collect();
            labels.names.extend(aliases);
        }
        labels
    }

    pub fn load_in(root: &Path) -> Self {
        let names: HashMap<String, String> = std::fs::read(root.join("remote-labels.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default();
        let has_relay_keys = names.keys().any(|key| key.starts_with("relay:"));
        Self { names, has_relay_keys }
    }

    fn lookup(&self, name: &str) -> Option<&str> {
        self.names.get(name).map(|s| s.trim()).filter(|s| !s.is_empty())
    }

    pub fn label<'a>(&'a self, name: &'a str) -> &'a str {
        self.lookup(name).unwrap_or(name)
    }

    pub fn for_spec(&self, spec: &RemoteSpec) -> Option<&str> {
        if let Some(target) = spec.host.strip_prefix("relay:") {
            // A connection may reuse another machine's relay ID as a local short name.
            // New projections carry explicit relay keys. Older projections are flat.
            if self.has_relay_keys {
                // Legacy SSH records can explicitly bind the same relay hint to
                // distinct machines. The vault emits a pair key for that case.
                let connection = format!("{}@{}", spec.name, spec.host);
                return self.lookup(&connection).or_else(|| self.lookup(&spec.host));
            }
            return self.lookup(&spec.name).or_else(|| self.lookup(target));
        }
        self.lookup(&spec.name)
    }
}

pub fn machine_caption(name: &str, label: &str) -> String {
    if label == name {
        name.to_owned()
    } else {
        format!("{label} [{name}]")
    }
}

///
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteSpec {
    pub name: String,
    ///
    pub host: String,
    ///
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub texo_home: Option<String>,
    ///
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub texo_bin: Option<String>,
    ///
    #[serde(default = "yes")]
    pub auto: bool,
}

fn yes() -> bool {
    true
}

impl RemoteSpec {
    pub fn texo_bin(&self) -> String {
        if let Some(path) = &self.texo_bin {
            return path.clone();
        }
        match &self.texo_home {
            Some(home) => format!("{home}/bin/texo"),
            None => "$HOME/.texo/bin/texo".to_string(),
        }
    }

    ///
    pub fn remote_socket(&self) -> Option<String> {
        self.texo_home
            .as_ref()
            .map(|home| format!("{home}/run/broker.sock"))
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "state", rename_all = "snake_case")]
pub enum RemoteState {
    Down,
    Connecting,
    Up {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        build: Option<String>,
        ///
        #[serde(default, skip_serializing_if = "Option::is_none")]
        home: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        machine: Option<String>,
    },
    Failed { message: String },
}

impl RemoteState {
    pub fn is_up(&self) -> bool {
        matches!(self, Self::Up { .. })
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteStatus {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(flatten)]
    pub spec: RemoteSpec,
    #[serde(flatten)]
    pub state: RemoteState,
    pub socket: PathBuf,
    ///
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub is_self: bool,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct LocalIdentity {
    pub relay_name: Option<String>,
    pub hostname: Option<String>,
}

impl LocalIdentity {
    ///
    pub fn is_self(&self, spec: &RemoteSpec) -> bool {
        if self.relay_name.as_deref().is_some_and(|n| {
            n.eq_ignore_ascii_case(&spec.name)
                || spec
                    .host
                    .strip_prefix("relay:")
                    .is_some_and(|h| n.eq_ignore_ascii_case(h))
        }) {
            return true;
        }
        let host = normalize_host(&spec.host);
        if matches!(host.as_str(), "localhost" | "127.0.0.1" | "::1") {
            return true;
        }
        self.hostname
            .as_deref()
            .is_some_and(|h| !host.is_empty() && normalize_host(h) == host)
    }
}

fn normalize_host(host: &str) -> String {
    let host = host.rsplit_once('@').map_or(host, |(_, h)| h);
    let host = host.trim().trim_end_matches('.').to_ascii_lowercase();
    host.strip_suffix(".local").map(str::to_string).unwrap_or(host)
}

///
///
pub fn validate_remote_name(name: &str) -> Result<(), String> {
    if name.is_empty() {
        return Err("Remote name must not be empty".into());
    }
    if name.len() > MAX_REMOTE_NAME {
        return Err(format!(
            "Remote name must be at most {MAX_REMOTE_NAME} characters (socket sun_path limit); {name:?} has {}",
            name.len()
        ));
    }
    if !name
        .chars()
        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
    {
        return Err(format!(
            "Remote name may contain only lowercase letters, digits and hyphens: {name:?}"
        ));
    }
    if name.starts_with('-') {
        return Err(format!("Remote name must not start with a hyphen: {name:?}"));
    }
    Ok(())
}

///
///
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteInfo {
    #[serde(default, alias = "ctx_bin", skip_serializing_if = "Option::is_none")]
    pub texo_bin: Option<String>,
    ///
    pub home: String,
    #[serde(alias = "ctx_home")]
    pub texo_home: String,
    pub broker_socket: String,
    pub build: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub broker_build: Option<String>,
    #[serde(default)]
    pub broker_stdio: bool,
    ///
    ///
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub machine: Option<String>,
}

///
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteFile {
    #[serde(default)]
    pub remotes: Vec<RemoteSpec>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn remote_info_accepts_legacy_names_and_keeps_new_wire_names() {
        // d1b65ef5 remote-info: home is the login directory, ctx_home is data.
        let legacy = serde_json::json!({
            "home": "/home/me", "ctx_home": "/home/me/.ctx-core",
            "ctx_bin": "/home/me/.ctx-core/bin/ctx", "broker_socket": "/s",
            "build": "d1b65ef5", "broker_build": "d1b65ef5", "broker_stdio": true
        });
        let info: RemoteInfo = serde_json::from_value(legacy).unwrap();
        assert_eq!(info.texo_home, "/home/me/.ctx-core");
        assert_eq!(info.texo_bin.as_deref(), Some("/home/me/.ctx-core/bin/ctx"));
        let wire = serde_json::to_value(&info).unwrap();
        assert_eq!(wire["texo_home"], "/home/me/.ctx-core");
        assert!(wire.get("ctx_home").is_none());
        assert!(wire.get("ctx_bin").is_none());
        assert_eq!(serde_json::from_value::<RemoteInfo>(wire).unwrap(), info);
    }

    #[test]
    fn remote_info_without_either_data_root_reports_the_missing_field() {
        let error = serde_json::from_value::<RemoteInfo>(serde_json::json!({
            "home": "/home/me", "broker_socket": "/s", "build": "aaaaaaa"
        })).unwrap_err().to_string();
        assert!(error.contains("missing field `texo_home`"), "{error}");
    }

    #[test]
    fn remote_info_rejects_both_spellings_of_a_path_field() {
        for (field, legacy, path) in [
            ("texo_home", "ctx_home", "/srv/.ctx-core"),
            ("texo_bin", "ctx_bin", "/srv/.ctx-core/bin/ctx"),
        ] {
            let mut wire = serde_json::json!({
                "home": "/home/me", "texo_home": "/srv/.texo-core",
                "texo_bin": "/srv/.texo-core/bin/texo", "broker_socket": "/s", "build": "aaaaaaa"
            });
            wire[legacy] = serde_json::json!(path);
            let error = serde_json::from_value::<RemoteInfo>(wire).unwrap_err().to_string();
            assert!(error.contains(&format!("duplicate field `{field}`")), "{error}");
        }
    }

    #[test]
    fn remote_info_with_no_home_still_reports_the_missing_field() {
        let error = serde_json::from_value::<RemoteInfo>(serde_json::json!({
            "broker_socket": "/s", "build": "aaaaaaa"
        })).unwrap_err().to_string();
        assert!(error.contains("missing field `home`"), "{error}");
    }

    #[test]
    fn renamed_remote_status_preserves_identity_and_label() {
        let old = serde_json::json!({
            "name": "mac-000000000001", "host": "relay:mac-000000000001",
            "auto": false, "state": "down", "socket": "/tmp/remote.sock"
        });
        assert!(serde_json::from_value::<RemoteStatus>(old.clone()).is_ok());
        let mut renamed = old.clone();
        renamed["display_name"] = serde_json::json!("书房");
        let status: RemoteStatus = serde_json::from_value(renamed).unwrap();
        let wire = serde_json::to_value(status).unwrap();
        assert_eq!(wire["name"], old["name"]);
        assert_eq!(wire["display_name"], "书房");
    }

    fn spec(name: &str) -> RemoteSpec {
        RemoteSpec {
            name: name.into(),
            host: "example.com".into(),
            texo_home: None,
            texo_bin: None,
            auto: true,
        }
    }

    #[test]
    fn a_plain_name_is_fine_and_the_awkward_ones_are_not() {
        assert!(validate_remote_name("dev").is_ok());
        assert!(validate_remote_name("gpu-01").is_ok());
        assert!(validate_remote_name("").is_err());
        assert!(validate_remote_name("-dev").is_err());
        assert!(validate_remote_name("Dev").is_err(), "大写会让路径大小写敏感性变成一个坑");
        assert!(validate_remote_name("a/b").is_err(), "路径分隔符绝对不能进 socket 路径");
        assert!(validate_remote_name("my remote").is_err());
        assert!(validate_remote_name(&"x".repeat(MAX_REMOTE_NAME + 1)).is_err());
    }

    #[test]
    fn the_remote_ctx_path_is_always_absolute() {
        assert_eq!(spec("dev").texo_bin(), "$HOME/.texo/bin/texo");

        let mut custom = spec("dev");
        custom.texo_home = Some("/opt/texo".into());
        assert_eq!(custom.texo_bin(), "/opt/texo/bin/texo");

        let mut explicit = spec("dev");
        explicit.texo_bin = Some("/usr/local/bin/texo".into());
        assert_eq!(explicit.texo_bin(), "/usr/local/bin/texo");
    }

    #[test]
    fn without_a_known_texo_home_the_remote_socket_has_to_be_asked_for() {
        assert_eq!(spec("dev").remote_socket(), None);

        let mut known = spec("dev");
        known.texo_home = Some("/home/me/.texo".into());
        assert_eq!(
            known.remote_socket().as_deref(),
            Some("/home/me/.texo/run/broker.sock")
        );
    }

    #[test]
    fn a_remote_file_round_trips_and_defaults_to_auto_connect() {
        let json = r#"{"remotes":[{"name":"dev","host":"me@dev.example.org"}]}"#;
        let file: RemoteFile = serde_json::from_str(json).unwrap();
        assert_eq!(file.remotes[0].host, "me@dev.example.org");
        assert!(file.remotes[0].auto, "加进来的机器默认就该连上");

        let back: RemoteFile =
            serde_json::from_str(&serde_json::to_string(&file).unwrap()).unwrap();
        assert_eq!(back, file);
    }

    #[test]
    fn status_keeps_the_ssh_error_verbatim() {
        let status = RemoteStatus {
            display_name: None,
            spec: spec("dev"),
            state: RemoteState::Failed {
                message: "Permission denied (publickey)".into(),
            },
            socket: PathBuf::from("/Users/x/.texo/run/r-dev.sock"),
            is_self: false,
        };
        let json = serde_json::to_value(&status).unwrap();
        assert_eq!(json["state"], "failed");
        assert_eq!(json["name"], "dev");
        assert!(
            json["message"].as_str().unwrap().contains("publickey"),
            "{json}"
        );
    }
}
