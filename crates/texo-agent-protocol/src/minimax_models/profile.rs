use super::{ThinkingMode, ThinkingModes};
use rusqlite::{Connection, OpenFlags};
use serde::Deserialize;
use serde_json::Value;
use std::{
    collections::HashMap,
    env,
    fs::File,
    io::BufReader,
    path::{Path, PathBuf},
};

#[derive(Default, Deserialize)]
#[serde(default)]
struct Config {
    provider: HashMap<String, Provider>,
    custom_provider: HashMap<String, Provider>,
    minimax_api: Option<Provider>,
    #[serde(rename = "minimaxModelSource")]
    source: String,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct Provider {
    models: HashMap<String, Model>,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct Model {
    thinking_config: Value,
}

impl Provider {
    fn modes(self) -> HashMap<String, ThinkingMode> {
        self.models
            .into_iter()
            .filter_map(|(name, model)| {
                let config = model.thinking_config;
                let mode = match config["mode"].as_str()? {
                    "forced_on" => ThinkingMode::Forced(true),
                    "forced_off" => ThinkingMode::Forced(false),
                    "switchable" => ThinkingMode::Switchable {
                        default_on: config
                            .get("default_value")
                            .filter(|v| !v.is_null())
                            .or_else(|| config.get("defaultValue"))
                            .is_some_and(|v| v == true || v == "true"),
                    },
                    _ => return None,
                };
                Some((name, mode))
            })
            .collect()
    }
}

fn config_path(root: &Path, session: &str) -> Option<PathBuf> {
    // A broker can replay sessions from different MCode profiles. Check the
    // session's identity before using this profile's capabilities. Never query
    // messages or open/create a writable vendor database.
    let conn = Connection::open_with_flags(
        root.join("v2/sqlite/runtime-state.sqlite"),
        OpenFlags::SQLITE_OPEN_READ_ONLY,
    )
    .ok()?;
    conn.query_row(
        "SELECT 1 FROM local_runtime_sessions WHERE session_id=?1",
        [session],
        |_| Ok(()),
    )
    .ok()?;
    Some(root.join("config.yaml"))
}

fn read_modes(path: &Path) -> Option<ThinkingModes> {
    let file = File::open(path).ok()?;
    let config: Config = serde_yaml::from_reader(BufReader::new(file)).ok()?;
    Some(provider_modes(config))
}

fn provider_modes(config: Config) -> ThinkingModes {
    let mut providers: ThinkingModes = config
        .provider
        .into_iter()
        .map(|(id, p)| (id, p.modes()))
        .collect();
    for (id, p) in config.custom_provider {
        providers.insert(format!("custom_provider:{id}"), p.modes());
    }
    if config.source == "minimax_api_key" {
        providers.remove("minimax");
        if let Some(api) = config.minimax_api {
            providers.insert("minimax".into(), api.modes());
        }
    }
    providers
}

/// Refresh the small model policy table only when MCode replaces its config.
#[derive(Debug, Default)]
pub struct Profile {
    path: Option<PathBuf>,
    stamp: Option<(std::time::SystemTime, u64)>,
    modes: ThinkingModes,
}

impl Profile {
    pub fn for_session(session: &str) -> Self {
        let root = [
            "MINIMAX_DATA_DIR",
            "MAVIS_DATA_DIR",
            "__MAVIS_RUNTIME_DATA_DIR",
        ]
        .iter()
        .find_map(|key| {
            env::var_os(key)
                .filter(|p| !p.is_empty())
                .map(PathBuf::from)
        })
        .or_else(|| {
            let home = env::var_os("HOME").or_else(|| env::var_os("USERPROFILE"))?;
            let name = env::var("__MAVIS_RUNTIME_PROFILE")
                .ok()
                .filter(|p| !p.is_empty() && !p.contains(['/', '\\']))
                .map_or_else(|| ".minimax".to_owned(), |p| format!(".minimax-{p}"));
            Some(PathBuf::from(home).join(name))
        });
        Self {
            path: root.and_then(|p| config_path(&p, session)),
            ..Self::default()
        }
    }

    pub fn modes(&mut self) -> &ThinkingModes {
        if let Some(path) = &self.path {
            let stamp = path
                .metadata()
                .ok()
                .and_then(|m| Some((m.modified().ok()?, m.len())));
            if self.stamp != stamp {
                self.modes = read_modes(path).unwrap_or_default();
                self.stamp = stamp;
            }
        }
        &self.modes
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn minimax_only_uses_the_active_catalog_for_each_provider() {
        let config = r#"
provider:
  minimax:
    models:
      Model: {thinking_config: {mode: forced_on}}
minimax_api:
  models:
    Model: {thinking_config: {mode: switchable, default_value: 'false'}}
custom_provider:
  demo:
    models:
      Model: {thinking_config: {mode: forced_off}}
      Other: {thinking_config: {mode: future}}
"#;
        let managed = provider_modes(serde_yaml::from_str(config).unwrap());
        assert!(matches!(
            managed["minimax"]["Model"],
            ThinkingMode::Forced(true)
        ));
        assert!(matches!(
            managed["custom_provider:demo"]["Model"],
            ThinkingMode::Forced(false)
        ));
        assert!(!managed["custom_provider:demo"].contains_key("Other"));

        let mut byok: Config = serde_yaml::from_str(config).unwrap();
        byok.source = "minimax_api_key".into();
        assert!(matches!(
            provider_modes(byok)["minimax"]["Model"],
            ThinkingMode::Switchable { default_on: false }
        ));
        let mut missing: Config = serde_yaml::from_str(config).unwrap();
        missing.source = "minimax_api_key".into();
        missing.minimax_api = None;
        assert!(!provider_modes(missing).contains_key("minimax"));
    }
}
