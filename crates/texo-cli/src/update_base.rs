/// Resolve the build-time feed once per channel. Bootstraps and manifest
/// validation must use exactly the same HTTPS directory.
pub(crate) fn normalize(configured: Option<&str>, public: &str) -> String {
    let value = configured.unwrap_or_default().trim();
    let valid = value.strip_prefix("https://").is_some_and(|authority| {
        !authority.starts_with('/') && !value.contains(char::is_whitespace) && !value.contains('\\')
    }) && reqwest::Url::parse(value).is_ok_and(|url| {
        url.host().is_some()
            && url.username().is_empty()
            && url.password().is_none()
            && url.query().is_none()
            && url.fragment().is_none()
    });
    if valid {
        format!("{}/", value.trim_end_matches('/'))
    } else {
        public.to_owned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn feeds_are_https_directories_with_one_trailing_slash() {
        let public = "https://example.org/public/";
        for invalid in [
            None,
            Some("  "),
            Some("http://example.org"),
            Some("https://"),
            Some("https:///feed"),
            Some("https://host/feed?key=1"),
            Some("https://host/#fragment"),
            Some("https://a:b@host"),
        ] {
            assert_eq!(normalize(invalid, public), public);
        }
        for suffix in ["", "/", "///"] {
            let value = format!(" https://updates.example.org:8443/nested/feed{suffix} ");
            assert_eq!(
                normalize(Some(&value), public),
                "https://updates.example.org:8443/nested/feed/"
            );
        }
    }
}
