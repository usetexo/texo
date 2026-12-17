//! Immutable build identity, using the same TEXO_EDITION contract as tool/edition.py.
//! A launch environment or a custom home must never turn public diagnostics on.
pub fn diagnostics_enabled() -> bool { env!("TEXO_EDITION") == "internal" }

pub fn require_diagnostics() -> anyhow::Result<()> {
    anyhow::ensure!(diagnostics_enabled(), "Agent diagnostic logs are unavailable in the public edition");
    Ok(())
}

pub fn normalize_home_name(raw: Option<&str>) -> &str {
    match raw.map(str::trim) {
        Some(name) if !name.is_empty() && !name.contains('/') && name != "." && name != ".." => {
            name
        }
        _ => ".texo",
    }
}

pub fn default_home_name() -> &'static str {
    normalize_home_name(option_env!("TEXO_DEFAULT_HOME_NAME"))
}

pub fn resolve_texo_root(
    texo_home: Option<std::ffi::OsString>,
    home: Option<std::ffi::OsString>,
    default_leaf: &str,
) -> Option<std::path::PathBuf> {
    if let Some(dir) = texo_home
        && !dir.is_empty()
    {
        return Some(std::path::PathBuf::from(dir));
    }
    home.filter(|h| !h.is_empty())
        .map(std::path::PathBuf::from)
        .map(|p| p.join(normalize_home_name(Some(default_leaf))))
}

pub fn texo_root() -> Option<std::path::PathBuf> {
    resolve_texo_root(
        std::env::var_os("TEXO_HOME"),
        std::env::var_os("HOME"),
        default_home_name(),
    )
}

pub fn project_capabilities(fields: &mut serde_json::Value) {
    if !diagnostics_enabled() {
        if let Some(values) = fields["capabilities"].as_array_mut() {
            values.retain(|value| value != "diagnostic_export");
        }
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn diagnostics_capability_and_entry_follow_packaged_edition() {
        let enabled = super::diagnostics_enabled();
        assert_eq!(enabled, env!("TEXO_EDITION") == "internal");
        assert_eq!(super::require_diagnostics().is_ok(), enabled);
        let mut fields = serde_json::json!({"capabilities":["prompt", "persistent_transcript", "diagnostic_export"]});
        super::project_capabilities(&mut fields);
        assert_eq!(fields["capabilities"].as_array().unwrap().contains(&serde_json::json!("diagnostic_export")), enabled);
        assert_eq!(fields["capabilities"][0], "prompt");
        assert_eq!(fields["capabilities"][1], "persistent_transcript");
    }

    #[test]
    fn default_home_resolution_respects_edition_and_explicit_texo_home() {
        use std::ffi::OsString;
        use std::path::PathBuf;

        assert_eq!(super::normalize_home_name(Some(" .texo-dev ")), ".texo-dev");
        assert_eq!(super::normalize_home_name(Some("../bad")), ".texo");
        assert_eq!(super::normalize_home_name(Some("")), ".texo");
        assert_eq!(super::normalize_home_name(Some("   ")), ".texo");

        assert_eq!(
            super::resolve_texo_root(
                Some(OsString::from("/tmp/explicit")),
                Some(OsString::from("/Users/x")),
                ".texo-dev",
            ),
            Some(PathBuf::from("/tmp/explicit"))
        );
        assert_eq!(
            super::resolve_texo_root(
                Some(OsString::from("")),
                Some(OsString::from("/Users/x")),
                ".texo-dev",
            ),
            Some(PathBuf::from("/Users/x/.texo-dev"))
        );
        assert_eq!(
            super::resolve_texo_root(None, Some(OsString::from("/Users/x")), ".texo"),
            Some(PathBuf::from("/Users/x/.texo"))
        );
        assert_eq!(super::resolve_texo_root(None, None, ".texo-dev"), None);
    }
}
