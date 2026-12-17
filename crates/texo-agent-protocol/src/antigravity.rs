//! Antigravity ACP encodes provider errors (including quota exhaustion and
//! transient server/network failures) as a final standalone `\n⚠ %s\n`
//! assistant message followed by `end_turn`.
use crate::{Event, ev};
use serde_json::json;

const WARNING_PREFIX: &str = "⚠ ";
const QUOTA_BODIES: &[&str] = &[
    "Individual quota reached. Please upgrade your subscription to increase your limits.",
    "Third-party quota reached. Please switch to Gemini models or upgrade your subscription to increase your limits.",
];
const MAX_PROVIDER_NOTICE_BYTES: usize = 2048;

pub fn could_be_provider_notice_prefix(text: &str) -> bool {
    if text.is_empty()
        || text.len() > MAX_PROVIDER_NOTICE_BYTES
        || text.contains("\n\n")
        || text.contains("```")
    {
        return false;
    }
    "\n⚠ ".starts_with(text)
        || WARNING_PREFIX.starts_with(text)
        || text.starts_with("\n⚠ ")
        || text.starts_with(WARNING_PREFIX)
}

pub fn quota_failure(text: &str) -> Option<Event> {
    let body = text.trim().strip_prefix(WARNING_PREFIX)?;
    let suffix = QUOTA_BODIES
        .iter()
        .find_map(|prefix| body.strip_prefix(prefix))?;
    let mut fields = json!({"code":"quota_exhausted", "message":body});
    if !suffix.is_empty() {
        let mut duration = suffix.strip_prefix(" Resets in ")?.strip_suffix('.')?;
        let mut seconds = 0_u64;
        let mut units = 0;
        for (unit, scale) in [('d', 86400), ('h', 3600), ('m', 60), ('s', 1)] {
            let digits = duration.bytes().take_while(u8::is_ascii_digit).count();
            if digits > 0 && duration[digits..].starts_with(unit) {
                let count = duration[..digits].parse::<u64>().ok()?;
                seconds = seconds.checked_add(count.checked_mul(scale)?)?;
                duration = &duration[digits + 1..];
                units += 1;
            }
        }
        if !duration.is_empty() || units == 0 {
            return None;
        }
        fields["retry_after_seconds"] = json!(seconds);
    }
    Some(ev("turn_failed", fields))
}

pub fn provider_failure(text: &str, confirmed_error_step: bool) -> Option<Event> {
    let body = text.trim().strip_prefix(WARNING_PREFIX)?;
    if body.is_empty() {
        return None;
    }
    if QUOTA_BODIES.iter().any(|prefix| body.starts_with(prefix)) {
        if let Some(event) = quota_failure(text) {
            return Some(event);
        }
        if !confirmed_error_step {
            return None;
        }
    }
    let event = match body {
        "There was a network issue connecting to the server, please try again." => {
            ev("turn_failed", json!({"code":"network_error", "reason":"transient_error", "message":body}))
        }
        "Our servers are experiencing high traffic right now, please try again in a minute." => {
            ev("turn_failed", json!({"code":"server_overloaded", "reason":"transient_error", "message":body}))
        }
        "Authentication expired. Please log back in." => {
            ev("turn_failed", json!({"code":"auth_required", "reason":"auth_required", "message":body}))
        }
        "You have exhausted your quota on this model." => {
            ev("turn_failed", json!({"code":"quota_exhausted", "message":body}))
        }
        "Your AI credits balance is too low to continue."
        | "Your organization's prepaid balance is insufficient. Contact your administrator to add funds." => {
            ev("turn_failed", json!({"code":"credits_exhausted", "message":body}))
        }
        "Verification Required" => {
            ev("turn_failed", json!({"code":"verification_required", "message":body}))
        }
        "The requested model was not found, or your project does not have access to it." => {
            ev("turn_failed", json!({"code":"model_unavailable", "message":body}))
        }
        "Model produced invalid output."
        | "The model produced an invalid tool call."
        | "model output must contain either output text or tool calls, these cannot both be empty, please try again" => {
            ev("turn_failed", json!({"code":"model_output_error", "message":body}))
        }
        "The model encountered an internal error." => {
            ev("turn_failed", json!({"code":"model_internal_error", "message":body}))
        }
        "The response was blocked by content safety filters." => {
            ev("turn_failed", json!({"code":"content_blocked", "message":body}))
        }
        "Agent execution terminated due to error." => {
            ev("turn_failed", json!({"code":"provider_error", "message":body}))
        }
        _ => {
            let wire_framed = text.starts_with("\n⚠ ")
                && text.ends_with('\n')
                && text.len() <= MAX_PROVIDER_NOTICE_BYTES
                && !body.contains("\n\n")
                && !body.contains("```");
            if confirmed_error_step || wire_framed {
                ev("turn_failed", json!({"code":"provider_error", "message":body}))
            } else {
                return None;
            }
        }
    };
    Some(event)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn standalone_notice_and_optional_duration() {
        let individual = format!("{WARNING_PREFIX}{}", QUOTA_BODIES[0]);
        let third_party = format!("{WARNING_PREFIX}{}", QUOTA_BODIES[1]);
        let parsed_ind = quota_failure(&individual).unwrap();
        assert_eq!(parsed_ind.fields.get("retry_after_seconds"), None);
        assert_eq!(parsed_ind.fields["message"], QUOTA_BODIES[0]);
        let parsed_tp = quota_failure(&third_party).unwrap();
        assert_eq!(parsed_tp.fields.get("retry_after_seconds"), None);
        assert_eq!(parsed_tp.fields["message"], QUOTA_BODIES[1]);

        let actual = format!("\n{individual} Resets in 56h40m9s.\n");
        let parsed = quota_failure(&actual).unwrap();
        assert_eq!(parsed.fields["retry_after_seconds"], 204009);
        assert!(!parsed.fields["message"].as_str().unwrap().starts_with(WARNING_PREFIX));

        let third_party_actual = format!("\n{third_party} Resets in 3h21m19s.\n");
        let parsed = quota_failure(&third_party_actual).unwrap();
        assert_eq!(parsed.fields["code"], "quota_exhausted");
        assert_eq!(parsed.fields["retry_after_seconds"], 12079);
        assert_eq!(
            parsed.fields["message"],
            format!("{} Resets in 3h21m19s.", QUOTA_BODIES[1])
        );

        for text in [
            format!("Example: {individual}"),
            format!("{individual}\nfollow-up"),
            format!("Example: {third_party}"),
            format!("{third_party}\nfollow-up"),
            format!("{individual} Resets in nope."),
            format!("{individual} Resets in 5h2h."),
        ] {
            assert!(quota_failure(&text).is_none());
        }
    }

    #[test]
    fn classifies_known_and_dynamic_provider_failures_without_matching_prose() {
        let network = provider_failure(
            "\n⚠ There was a network issue connecting to the server, please try again.\n",
            false,
        )
        .unwrap();
        assert_eq!(network.kind, "turn_failed");
        assert_eq!(network.fields["code"], "network_error");
        assert_eq!(network.fields["reason"], "transient_error");
        assert_eq!(
            network.fields["message"],
            "There was a network issue connecting to the server, please try again."
        );

        let overloaded = provider_failure(
            "\n⚠ Our servers are experiencing high traffic right now, please try again in a minute.\n",
            false,
        )
        .unwrap();
        assert_eq!(overloaded.fields["code"], "server_overloaded");
        assert_eq!(overloaded.fields["reason"], "transient_error");

        let auth = provider_failure(
            "\n⚠ Authentication expired. Please log back in.\n",
            false,
        )
        .unwrap();
        assert_eq!(auth.fields["code"], "auth_required");
        assert_eq!(auth.fields["reason"], "auth_required");

        let client_quota = provider_failure(
            "\n⚠ You have exhausted your quota on this model.\n",
            false,
        )
        .unwrap();
        assert_eq!(client_quota.fields["code"], "quota_exhausted");
        assert_eq!(client_quota.fields.get("reason"), None);

        for (body, code) in [
            ("Your AI credits balance is too low to continue.", "credits_exhausted"),
            (
                "Your organization's prepaid balance is insufficient. Contact your administrator to add funds.",
                "credits_exhausted",
            ),
            ("Verification Required", "verification_required"),
            (
                "The requested model was not found, or your project does not have access to it.",
                "model_unavailable",
            ),
            ("Model produced invalid output.", "model_output_error"),
            ("The model produced an invalid tool call.", "model_output_error"),
            (
                "model output must contain either output text or tool calls, these cannot both be empty, please try again",
                "model_output_error",
            ),
            ("The model encountered an internal error.", "model_internal_error"),
            ("The response was blocked by content safety filters.", "content_blocked"),
            ("Agent execution terminated due to error.", "provider_error"),
        ] {
            let framed = format!("\n⚠ {body}\n");
            let event = provider_failure(&framed, false).unwrap();
            assert_eq!(event.fields["code"], code, "{body}");
            assert_eq!(event.fields.get("reason"), None, "{body}");
            assert_eq!(event.fields["message"], body);
        }

        let dynamic = provider_failure("\n⚠ Service maintenance in progress.\n", false).unwrap();
        assert_eq!(dynamic.fields["code"], "provider_error");
        assert_eq!(dynamic.fields.get("reason"), None);
        assert_eq!(dynamic.fields["message"], "Service maintenance in progress.");

        assert!(provider_failure("⚠ Service maintenance in progress.", false).is_none());
        let confirmed = provider_failure("⚠ Service maintenance in progress.", true).unwrap();
        assert_eq!(confirmed.fields["code"], "provider_error");
        assert_eq!(confirmed.fields["message"], "Service maintenance in progress.");

        for prose in [
            "Example: ⚠ There was a network issue connecting to the server, please try again.",
            "⚠ Warning\n\nDetails",
            "\n⚠ Heading\n\nBody\n",
            "\n⚠ code\n```sh\n```\n",
        ] {
            assert!(provider_failure(prose, false).is_none(), "{prose}");
        }
    }

    #[test]
    fn detects_streaming_provider_notice_prefixes_conservatively() {
        for prefix in [
            "\n",
            "\n⚠",
            "\n⚠ ",
            "⚠",
            "⚠ ",
            "\n⚠ There was a network issue",
            "⚠ Authentication expired.",
        ] {
            assert!(could_be_provider_notice_prefix(prefix), "{prefix:?}");
        }
        for non_prefix in [
            "",
            "Hello",
            "\nHello",
            "\n⚠ Heading\n\nBody",
            "\n⚠ ```rust\n",
        ] {
            assert!(!could_be_provider_notice_prefix(non_prefix), "{non_prefix:?}");
        }
    }
}
