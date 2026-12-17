//! Behavioral guidance selected for the execution model, independently of wire protocols.
//! Keep adaptations opt-in by exact model ID; do not infer them for a whole model family.
use crate::protocol::Message;

/// The caller supplies Provider::model_id(), which resolves supported provider prefixes.
/// Rebuilt per turn instead of stored in history, so switching models drops old guidance.
pub fn for_model(model: &str) -> Option<Message> {
    let text = match model {
        "glm-5.3-flash" => include_str!("model_instructions/glm-5.3-flash.txt"),
        _ => return None,
    };
    Some(Message::text("system", text))
}
