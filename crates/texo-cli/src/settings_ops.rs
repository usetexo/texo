//!
//!
//!
//!
//!

use std::path::PathBuf;

use anyhow::{Context, Result, bail};
use serde_json::{Map, Value};

///
const WRITABLE: &[&str] = &[
    "homePage",            // Default page for new web tabs
    "agentDefaultView",    // Default view for agent sessions
    "agentRememberView",   // Remember the last view
    "newSessionProgram",   // Default program for new sessions
    "webEngine",           // Browser engine
    "webIdleMinutes",      // Idle timeout for discarding web pages
    "webAutoPictureInPicture", // Automatically enter picture-in-picture when switching away
    "syncWebTabs",         // Sync web tabs
    "syncSidebar",         // Sync the sidebar structure
    "miniPlayerBarHidden", // Mini player bar visibility
    "claudeAgentsEnabled", // Show the Claude panel and TUI in the New menu
    "claudeLaunchMode",    // Use panel or tmux for the unified Claude launcher
];

pub fn path() -> PathBuf {
    texo_proto::paths::root().join("settings.json")
}

pub fn read() -> Result<Value> {
    crate::settings_transactions::read(&path())
}

pub fn patch(patch: &Value) -> Result<Value> {
    let incoming = patch.as_object().context("Expected an object")?;
    validate(incoming)?;
    crate::settings_transactions::legacy_patch(&path(), incoming)
}

pub(crate) fn validate(incoming: &Map<String, Value>) -> Result<()> {
    for (key, value) in incoming {
        if !WRITABLE.contains(&key.as_str()) { bail!("`{key}` is not an editable setting"); }
        // null retains native decodeIfPresent reset semantics. Invalid types must
        // never poison the shared document and make the native decoder fail.
        let valid = value.is_null() || match key.as_str() {
            "homePage" | "agentDefaultView" | "newSessionProgram" | "webEngine" | "claudeLaunchMode" => value.is_string(),
            "webIdleMinutes" => value.as_i64().is_some(),
            _ => value.is_boolean(),
        };
        if !valid { bail!("Invalid value type for `{key}`"); }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_outside_the_allow_list_are_refused_by_name() {
        let bad = serde_json::json!({"webProfiles": {"偷来的": 1}});
        let e = patch(&bad).unwrap_err().to_string();
        assert!(e.contains("webProfiles"), "要说清是哪个键：{e}");
    }

    #[test]
    fn a_mix_of_allowed_and_not_is_refused_as_a_whole() {
        let bad = serde_json::json!({"homePage": "x", "syncServer": "evil"});
        assert!(patch(&bad).is_err());
    }

    #[test]
    fn merging_leaves_every_other_key_alone() {
        let mut root = serde_json::json!({
            "homePage": "old",
            "webProfiles": {"example.com": "keep-me"},
            "futureKey": [1, 2, 3],
        });
        let incoming = serde_json::json!({"homePage": "new"});
        let obj = root.as_object_mut().unwrap();
        for (k, v) in incoming.as_object().unwrap() {
            obj.insert(k.clone(), v.clone());
        }
        assert_eq!(root["homePage"], "new");
        assert_eq!(root["webProfiles"]["example.com"], "keep-me");
        assert_eq!(root["futureKey"][2], 3);
    }

    #[test]
    fn the_allow_list_has_no_secrets_in_it() {
        for key in WRITABLE {
            for danger in ["apiKey", "token", "password", "syncServer", "webProfiles"] {
                assert!(!key.contains(danger), "{key} 不该在白名单里");
            }
        }
    }

    #[test]
    fn a_patch_that_is_not_an_object_is_refused() {
        assert!(patch(&serde_json::json!([1, 2])).is_err());
        assert!(patch(&serde_json::json!("x")).is_err());
    }

    ///
    ///
    #[test]
    fn the_allow_list_matches_the_golden_the_kotlin_client_reads() {
        let text = serde_json::to_string_pretty(&serde_json::json!({"writable": WRITABLE}))
            .unwrap()
            + "\n";
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../test-fixtures/settings-writable-golden.json");
        if std::env::var_os("TEXO_UPDATE_GOLDEN").is_some() {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, &text).unwrap();
            return;
        }
        let have = std::fs::read_to_string(&path).unwrap_or_else(|e| {
            panic!(
                "读不到 {}（{e}）。第一次生成：TEXO_UPDATE_GOLDEN=1 cargo test -p texo-cli settings_ops",
                path.display()
            )
        });
        assert_eq!(
            have, text,
            "可写的键变了。确认这是有意的，然后 TEXO_UPDATE_GOLDEN=1 重新生成 —— \
             少一个键的话手机上那一项会变成「点了没反应」。"
        );
    }
}
