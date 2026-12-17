//! Declared and observed image input capabilities, scoped to an inference route.
use crate::{config::ProviderKind, provider::Provider};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Rejection {
    provider: ProviderKind,
    base_url: String,
    model: String,
}

/// Missing metadata is unknown, not proof that a model accepts images.
pub fn from_metadata(value: &Value) -> Option<bool> {
    if let Some(input) = value["modalities"]["input"]
        .as_array()
        .or_else(|| value["input_modalities"].as_array())
        .filter(|input| !input.is_empty() && input.iter().all(Value::is_string))
    {
        // Model catalogs may declare either the modality or individual MIME types.
        return Some(input.iter().filter_map(Value::as_str)
            .any(|modality| modality == "image" || modality.starts_with("image/")));
    }
    value["capabilities"]["image_input"]["supported"].as_bool()
}

pub fn unsupported_response(status: u16, body: &[u8]) -> bool {
    matches!(status, 400 | 422)
        && serde_json::from_slice::<Value>(body).ok().is_some_and(|v| {
            let error = v.get("error").unwrap_or(&v);
            let Some(message) = error["message"].as_str().or_else(|| error.as_str()) else {
                return false;
            };
            let message = message.to_ascii_lowercase();
            (message.contains("image_url")
                && message.contains("only supported by")
                && message.contains("model"))
                || message.contains("image_url is not supported")
                || [
                    "does not support image input",
                    "doesn't support image input",
                    "does not support images",
                    "doesn't support images",
                    "does not support image_url",
                    "image input is not supported",
                    "image inputs are not supported",
                    "image input not supported",
                    "image inputs not supported",
                    "image input is unsupported",
                    "image inputs are unsupported",
                ]
                .iter()
                .any(|needle| message.contains(needle))
        })
}

impl Provider {
    fn image_route(&self, model: &str) -> Rejection {
        let model = if self.is_opencode() {
            model
                .strip_prefix(&format!("{}/", crate::opencode::channel_id(self.kind)))
                .unwrap_or(model)
        } else {
            model
        };
        Rejection {
            provider: self.kind,
            base_url: self.base_url.clone(),
            model: model.into(),
        }
    }

    pub fn image_support_for(&self, model: &str) -> Option<bool> {
        let route = self.image_route(model);
        if self.image_rejections.lock().unwrap().contains(&route) {
            return Some(false);
        }
        self.image_catalog.get(&route.model).copied()
    }

    pub fn image_support(&self) -> Option<bool> {
        self.image_support_for(&self.model)
    }

    pub fn reject_image_input(&self) -> Rejection {
        let route = self.image_route(&self.model);
        let mut rejections = self.image_rejections.lock().unwrap();
        if !rejections.contains(&route) {
            rejections.push(route.clone());
        }
        route
    }

    /// An explicit idle refresh lets the user recheck a changed upstream model.
    pub fn reset_image_rejections(&self) {
        self.image_rejections
            .lock()
            .unwrap()
            .retain(|route| route.provider != self.kind || route.base_url != self.base_url);
    }

    pub fn image_tool_error(&self, name: &str) -> Option<Value> {
        (matches!(name, "view_image" | "computer") && self.image_support() == Some(false)).then(|| json!({
            "ok":false,"error_code":"image_input_unsupported","retryable":false,
            "error":"The current model does not support image input. This image was not read. Continue text-only work if appropriate; switch to an image-capable model to inspect images or verify visual requirements. Do not claim visual inspection or verification from filenames, placeholders, or successful text-only requests."
        }))
    }

    pub fn model_history<'a>(
        &self,
        history: &'a [crate::protocol::Message],
    ) -> std::borrow::Cow<'a, [crate::protocol::Message]> {
        let supported = self.image_support() != Some(false);
        let projected = if supported && self.tool_image_history_limit() == 8 {
            crate::image_tool::model_history_with_limit(history, 8)
        } else {
            crate::image_tool::history_for_model(history, supported)
        };
        crate::image_tool::compact_browser_receipts(projected)
    }

    /// A measured Kimi Code route with a large context can retain more
    /// lossless observations. Unknown/smaller routes keep the existing limit.
    pub fn tool_image_history_limit(&self) -> usize {
        let official_kimi = self.image_support() != Some(false)
            && self.kind == ProviderKind::KimiCode
            && self.model_id() == "k3.1-pro"
            && reqwest::Url::parse(&self.base_url).is_ok_and(|url| {
                url.scheme() == "https" && url.port_or_known_default() == Some(443)
                    && url.username().is_empty() && url.password().is_none()
                    && matches!(url.host_str(), Some("api.kimi.com" | "api.kimi.ai"))
                    && url.path().trim_end_matches('/') == "/coding/v1"
            });
        if official_kimi && self.context_limits().is_some_and(|c| c.context_window >= 262_144) {
            8
        } else {
            4
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn longer_history_is_scoped_to_large_official_kimi_route() {
        let mut provider=Provider::new("test".into(),"https://api.kimi.com/coding/v1".into(),"k3.1-pro".into()).unwrap();
        provider.kind=ProviderKind::KimiCode;
        assert_eq!(provider.tool_image_history_limit(),4);
        provider.context_overrides.insert("k3.1-pro".into(),crate::context_budget::Limits{context_window:1_048_576,max_output_tokens:None,max_input_tokens:None});
        assert_eq!(provider.tool_image_history_limit(),8);
        provider.base_url="https://proxy.example/v1".into();
        assert_eq!(provider.tool_image_history_limit(),4);
        provider.base_url="https://api.kimi.com/coding/v1".into();
        provider.context_overrides.get_mut("k3.1-pro").unwrap().context_window=128_000;
        assert_eq!(provider.tool_image_history_limit(),4);
    }

    #[test]
    fn capability_errors_do_not_match_size_format_auth_or_schema_failures() {
        for message in [
            "Upstream request failed: [400] This model does not support image inputs",
            "Invalid content type. image_url is only supported by certain models",
            "Image input is not supported for this model",
        ] {
            let body = serde_json::to_vec(&json!({"error":{"message":message}})).unwrap();
            assert!(unsupported_response(400, &body));
            assert!(unsupported_response(422, &body));
            assert!(!unsupported_response(401, &body));
            assert!(!unsupported_response(500, &body));
        }
        for message in [
            "Unsupported image format",
            "This model does not support image format webp",
            "Image exceeds maximum size",
            "Invalid image_url",
            "Invalid tool schema",
        ] {
            assert!(!unsupported_response(
                400,
                &serde_json::to_vec(&json!({"error":{"message":message}})).unwrap()
            ));
        }
    }

    #[test]
    fn metadata_distinguishes_unknown_from_text_only() {
        assert_eq!(
            from_metadata(&json!({"modalities":{"input":["text"]}})),
            Some(false)
        );
        assert_eq!(
            from_metadata(&json!({"modalities":{"input":["text","image"]}})),
            Some(true)
        );
        assert_eq!(
            from_metadata(&json!({"input_modalities":["text"]})),
            Some(false)
        );
        assert_eq!(from_metadata(&json!({"modalities":{"input":[]}})), None);
        assert_eq!(from_metadata(&json!({})), None);
    }

    #[test]
    fn metadata_accepts_image_mime_types_in_both_modality_schemas() {
        for image in ["image", "image/jpeg", "image/png", "image/webp", "image/gif", "image/heic", "image/*"] {
            for input in [json!(["text", image]), json!([image, "video/mp4", "text"])] {
                for metadata in [json!({"modalities":{"input":input}}), json!({"input_modalities":input})] {
                    assert_eq!(from_metadata(&metadata), Some(true), "{metadata}");
                }
            }
        }
        for input in [json!(["text"]), json!(["text", "video/mp4", "audio/wav", "application/pdf"]),
            json!(["text", "image_generation", "application/image", "text/image"])] {
            for metadata in [json!({"modalities":{"input":input}}), json!({"input_modalities":input})] {
                assert_eq!(from_metadata(&metadata), Some(false), "{metadata}");
            }
        }
    }
}
