//!

use std::fmt;

use rand::Rng;
use serde::{Deserialize, Serialize};

const ALPHABET: &[u8] = b"23456789abcdefghjkmnpqrstvwxyz";
const LEN: usize = 6;

macro_rules! short_id {
    ($name:ident, $prefix:literal) => {
        #[derive(Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
        #[serde(transparent)]
        pub struct $name(String);

        impl $name {
            pub fn generate() -> Self {
                let mut rng = rand::rng();
                let s = (0..LEN)
                    .map(|_| ALPHABET[rng.random_range(0..ALPHABET.len())] as char)
                    .collect();
                Self(s)
            }

            pub fn as_str(&self) -> &str {
                &self.0
            }

            ///
            pub fn matches_prefix(&self, prefix: &str) -> bool {
                !prefix.is_empty() && self.0.starts_with(&prefix.to_ascii_lowercase())
            }

            pub fn from_raw(s: impl Into<String>) -> Self {
                Self(s.into())
            }

            pub const PREFIX: &'static str = $prefix;
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(&self.0)
            }
        }

        impl fmt::Debug for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                write!(f, "{}({})", stringify!($name), self.0)
            }
        }

        impl From<$name> for String {
            fn from(v: $name) -> String {
                v.0
            }
        }
    };
}

short_id!(SessionId, "s");


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generated_ids_use_the_unambiguous_alphabet() {
        for _ in 0..200 {
            let id = SessionId::generate();
            assert_eq!(id.as_str().len(), LEN);
            for c in id.as_str().bytes() {
                assert!(ALPHABET.contains(&c), "字母表外的字符: {}", c as char);
            }
        }
    }

    #[test]
    fn prefix_matching_is_case_insensitive_and_rejects_empty() {
        let id = SessionId::from_raw("a3f9k2");
        assert!(id.matches_prefix("a3f"));
        assert!(id.matches_prefix("A3F"));
        assert!(id.matches_prefix("a3f9k2"));
        assert!(!id.matches_prefix("3f9"));
        assert!(!id.matches_prefix(""), "空前缀不该匹配任何东西");
    }
}
