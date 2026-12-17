//! Keep MiniMax's exact ACP option IDs for every action. Its model catalog
//! does not distinguish a forced reasoning variant from a user-facing toggle.
use percent_encoding::percent_decode_str;
use serde_json::{Value, json};
use std::collections::HashMap;

#[cfg(feature = "minimax-profile")]
mod profile;
#[cfg(feature = "minimax-profile")]
pub use profile::Profile;

#[derive(Clone, Copy, Debug)]
pub enum ThinkingMode {
    Forced(bool),
    Switchable { default_on: bool },
}

pub type ThinkingModes = HashMap<String, HashMap<String, ThinkingMode>>;

fn thinking_variant(id: &str) -> Option<(&str, bool)> {
    let (base, variant) = id.rsplit_once(":v:")?;
    let (provider, model) = base.strip_prefix("m:")?.split_once(':')?;
    if provider.is_empty() || model.is_empty() || model.contains(':') {
        return None;
    }
    match variant {
        "" => Some((base, false)),
        "thinking" => Some((base, true)),
        _ => None,
    }
}

fn mode_for(modes: &ThinkingModes, base: &str) -> Option<ThinkingMode> {
    let (provider, model) = base.strip_prefix("m:")?.split_once(':')?;
    let provider = percent_decode_str(provider).decode_utf8().ok()?;
    let model = percent_decode_str(model).decode_utf8().ok()?;
    modes.get(provider.as_ref())?.get(model.as_ref()).copied()
}

/// Project only pairs whose provider policy and both wire options are known.
/// A previously projected or unfamiliar catalog is already safe to forward.
pub fn model_rows(
    models: &[Value],
    selected: Option<&str>,
    modes: &ThinkingModes,
) -> Option<Vec<Value>> {
    if modes.is_empty() {
        return None;
    }
    let mut pairs: HashMap<&str, [Option<usize>; 2]> = HashMap::new();
    for (index, row) in models.iter().enumerate() {
        if let Some((base, on)) = row["id"].as_str().and_then(thinking_variant) {
            pairs.entry(base).or_default()[usize::from(on)] = Some(index);
        }
    }
    let mut replacements = HashMap::new();
    let mut hidden = std::collections::HashSet::new();
    for (base, indices) in pairs {
        let [Some(off), Some(on)] = indices else {
            continue;
        };
        let Some(mode) = mode_for(modes, base) else {
            continue;
        };
        let current = selected
            .and_then(thinking_variant)
            .filter(|(key, _)| *key == base)
            .map(|(_, enabled)| enabled);
        let enabled = match mode {
            ThinkingMode::Forced(value) => {
                // A contradictory live report takes precedence over cached capabilities.
                if current.is_some_and(|v| v != value) {
                    continue;
                }
                value
            }
            ThinkingMode::Switchable { default_on } => current.unwrap_or(default_on),
        };
        let mut row = models[if enabled { on } else { off }].clone();
        row["name"] = models[off]["name"].clone();
        if matches!(mode, ThinkingMode::Switchable { .. }) {
            row["thinking_options"] = json!({"off": models[off]["id"], "on": models[on]["id"]});
        }
        replacements.insert(off.min(on), row);
        hidden.insert(off.max(on));
    }
    if replacements.is_empty() {
        return None;
    }
    Some(
        models
            .iter()
            .enumerate()
            .filter(|(i, _)| !hidden.contains(i))
            .map(|(i, row)| replacements.remove(&i).unwrap_or_else(|| row.clone()))
            .collect(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn minimax_new_models_follow_their_own_provider_and_only_advertised_actions() {
        let modes = ThinkingModes::from([(
            "custom_provider:lab".into(),
            HashMap::from([
                ("Next".into(), ThinkingMode::Forced(false)),
                ("One".into(), ThinkingMode::Switchable { default_on: true }),
            ]),
        )]);
        let raw = [
            json!({"id":"m:custom_provider%3Alab:Next:v:thinking","name":"Next · thinking"}),
            json!({"id":"m:custom_provider%3Alab:Next:v:","name":"Next"}),
            json!({"id":"m:custom_provider%3Alab:Next:v:fast","name":"Next · fast"}),
            json!({"id":"m:custom_provider%3Alab:One:v:thinking","name":"One · thinking"}),
            json!({"id":"m:other:Next:v:","name":"Next"}),
            json!({"id":"m:other:Next:v:thinking","name":"Next · thinking"}),
        ];
        let rows = model_rows(&raw, None, &modes).unwrap();
        assert_eq!(rows, raw[1..]);
        // A conflicting currentValue is stronger evidence than locally stored capabilities.
        assert!(model_rows(&raw, raw[0]["id"].as_str(), &modes).is_none());
    }
}
