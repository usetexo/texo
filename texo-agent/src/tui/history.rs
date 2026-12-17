use serde_json::Value;

#[derive(Default)]
pub struct History {
    sequence: u64,
    pub replaying: bool,
    pub turn: Option<String>,
}
impl History {
    // All panels share this cursor. Replay envelopes have no sequence number.
    pub fn accept(&mut self, e: &Value) -> bool {
        match e["type"].as_str() {
            Some("replay_begin") => {
                self.replaying = true;
                return false;
            }
            Some("replay_end") => {
                self.replaying = false;
                return false;
            }
            _ => {}
        }
        if let Some(seq) = e["seq"].as_u64() {
            if seq <= self.sequence {
                return false;
            }
            self.sequence = seq
        }
        true
    }
    pub fn project(&mut self, e: &Value) -> Option<String> {
        let kind = e["type"].as_str()?;
        let text = e["text"].as_str().unwrap_or("");
        match kind {
            "session_started" => {
                self.turn = None;
                Some(format!("Session {}", e["session_id"].as_str()?))
            }
            "turn_started" => {
                self.turn = e["turn_id"].as_str().map(String::from);
                Some(format!(
                    "turn_started · {}",
                    self.turn.as_deref().unwrap_or("")
                ))
            }
            "turn_completed" | "turn_failed" | "turn_cancelled" => {
                self.turn = None;
                Some(format!("{} {}", kind, e["message"].as_str().unwrap_or("")))
            }
            "user_message" => {
                let names = ["images", "files"]
                    .iter()
                    .filter_map(|k| e[*k].as_array())
                    .flatten()
                    .filter_map(|a| a["name"].as_str())
                    .collect::<Vec<_>>();
                Some(format!("You · {text} {}", names.join(" ")))
            }
            "configuration_required"
            | "protocol_error"
            | "steer_rejected"
            | "prompt_rejected"
            | "notice"
            | "model_selection_error"
            | "permission_mode_error" => Some(format!(
                "{kind} · {}",
                e["message"].as_str().or(e["reason"].as_str()).unwrap_or("")
            )),
            _ => None,
        }
    }
}
