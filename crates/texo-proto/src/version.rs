//!
//!

pub const BUILD_SHA: &str = env!("TEXO_BUILD_SHA");
pub const BUILD_VERSION_CODE: &str = env!("TEXO_BUILD_VERSION_CODE");

///
pub fn compatible(a: &str, b: &str) -> bool {
    a == b || a == "unknown" || b == "unknown"
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_same_baseline_matches() {
        assert!(compatible("aafc175", "aafc175"));
    }

    #[test]
    fn two_different_baselines_do_not() {
        assert!(!compatible("aafc175", "5f9a098"));
    }

    #[test]
    fn an_unknown_baseline_never_triggers_a_restart() {
        assert!(compatible("unknown", "aafc175"));
        assert!(compatible("aafc175", "unknown"));
    }

    #[test]
    fn the_compiled_in_baseline_is_never_empty() {
        assert!(!BUILD_SHA.is_empty(), "build.rs 必须给出一个值");
    }
}
