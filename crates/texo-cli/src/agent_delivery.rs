//! A receipt describes runtime acceptance, never successful task execution.
use anyhow::{Result, ensure};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::HashMap;

#[derive(Default)]
pub(crate) struct Receipts(HashMap<String, Receipt>);
#[derive(Default)]
struct Receipt {
    fingerprint: Option<String>,
    accepted: bool,
    rejected: bool,
    event: Option<Value>,
}

impl Receipts {
    pub fn observe(&mut self, value: &Value) {
        let Some(id) = value["request_id"].as_str() else {
            return;
        };
        match value["type"].as_str() {
            Some("prompt_received") => {
                self.0.entry(id.into()).or_default().fingerprint =
                    value["fingerprint"].as_str().map(str::to_owned)
            }
            Some("user_message" | "prompt_accepted") => {
                let receipt = self.0.entry(id.into()).or_default();
                receipt.accepted = true;
                receipt.event = Some(value.clone());
            }
            Some("prompt_rejected") => {
                let receipt = self.0.entry(id.into()).or_default();
                receipt.rejected = true;
                receipt.event = Some(value.clone());
            }
            _ => {}
        }
    }
    pub fn fingerprint(input: &Value) -> String {
        let mut payload = json!({"type":input["type"],"text":input["text"],"images":input["images"],
            "files":input["files"],"expected_turn_id":input["expected_turn_id"]});
        if input["type"] == "prompt_with_model" {
            payload["require_model"] = input["require_model"].clone();
        }
        format!("{:x}", Sha256::digest(payload.to_string().as_bytes()))
    }
    pub fn is_new(&self, id: &str, fingerprint: &str) -> Result<bool> {
        if let Some(receipt) = self.0.get(id) {
            ensure!(
                receipt.fingerprint.as_deref() == Some(fingerprint),
                "Message content differs for the same ID; not sent again"
            );
            return Ok(false);
        }
        Ok(true)
    }
    pub fn status(&self, id: &str) -> &'static str {
        match self.0.get(id) {
            Some(receipt) if receipt.accepted => "accepted",
            Some(receipt) if receipt.rejected => "rejected",
            Some(_) => "unknown",
            None => "not_received",
        }
    }
    pub fn event(&self, id: &str) -> Option<Value> {
        self.0.get(id).and_then(|receipt| receipt.event.clone())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn guarded_prompts_pin_the_model_and_keep_a_negative_receipt() {
        let mut receipts = Receipts::default();
        let mut input = json!({"type":"prompt_with_model","text":"once",
            "require_model":{"model":"sol","effort":"xhigh"}});
        let fingerprint = Receipts::fingerprint(&input);
        receipts.observe(&json!({"type":"prompt_received","request_id":"first","fingerprint":fingerprint}));
        receipts.observe(&json!({"type":"prompt_rejected","request_id":"first","reason":"model_selection_changed"}));
        assert_eq!(receipts.status("first"), "rejected");
        assert!(!receipts.is_new("first", &fingerprint).unwrap());
        input["require_model"]["effort"] = json!("high");
        assert!(receipts.is_new("first", &Receipts::fingerprint(&input)).is_err());
    }

    #[test]
    fn reserved_but_unaccepted_is_unknown_and_never_replayed() {
        let mut receipts = Receipts::default();
        let input = json!({"type":"prompt","text":"run once","request_id":"original"});
        let fingerprint = Receipts::fingerprint(&input);
        assert!(receipts.is_new("original", &fingerprint).unwrap());
        receipts.observe(
            &json!({"type":"prompt_received","request_id":"original","fingerprint":fingerprint}),
        );
        assert_eq!(receipts.status("original"), "unknown");
        assert!(!receipts.is_new("original", &fingerprint).unwrap());
        assert!(receipts.is_new("original", "other-body").is_err());
        receipts.observe(&json!({"type":"user_message","request_id":"original"}));
        assert_eq!(receipts.status("original"), "accepted");
        assert_eq!(receipts.status("absent"), "not_received");
    }
}
