//! Typed results for shell workflows. The runtime's per-request ledger owns task state.
use anyhow::{Context, Result, ensure};
use clap::ValueEnum;
use serde_json::{Value, json};
use std::{fmt, time::Duration};
use texo_proto::{
    agent_session::Action,
    broker::{Request, Response},
};
use tokio::time::{sleep, timeout};

#[derive(Clone, Copy, Debug, ValueEnum)]
pub enum ReturnType {
    Bool,
    Number,
    Integer,
    String,
    Array,
    Object,
    Null,
    Json,
    Text,
}

impl ReturnType {
    pub(crate) fn instruction(self) -> &'static str {
        match self {
            Self::Bool => "Only the JSON boolean true or false.",
            Self::Number => "Only a JSON number.",
            Self::Integer => "Only a JSON integer.",
            Self::String => "Only a quoted JSON string.",
            Self::Array => "Only a JSON array.",
            Self::Object => "Only a JSON object.",
            Self::Null => "Only the JSON literal null.",
            Self::Json => "Only one JSON value, without Markdown or commentary.",
            Self::Text => "Plain text.",
        }
    }

    fn parse(self, answer: &str) -> Option<Value> {
        if matches!(self, Self::Text) {
            return Some(Value::String(answer.into()));
        }
        let value: Value = serde_json::from_str(answer).ok()?;
        let valid = match self {
            Self::Bool => value.is_boolean(),
            Self::Number => value.is_number(),
            Self::Integer => value.is_i64() || value.is_u64(),
            Self::String => value.is_string(),
            Self::Array => value.is_array(),
            Self::Object => value.is_object(),
            Self::Null => value.is_null(),
            Self::Json => true,
            Self::Text => unreachable!(),
        };
        valid.then_some(value)
    }
}

#[derive(clap::Args)]
pub struct Args {
    /// Creation UUID of the initial task, or request ID from session send
    request_id: String,
    /// Session ID for a follow-up task; initial tasks can recover it from the original machine's creation receipt
    #[arg(long)]
    session: Option<String>,
    /// Validate the final response; boolean false exits with 1, other valid JSON values exit with 0
    #[arg(long, value_enum, default_value = "json")]
    returns: ReturnType,
    /// Seconds to wait; timeout exits with 75 while the task continues
    #[arg(long, default_value_t=30, value_parser=clap::value_parser!(u64).range(1..=86400))]
    timeout: u64,
    /// Output versioned JSON containing status, request_id, exit_code and optional value
    #[arg(long)]
    json: bool,
}

#[derive(Debug)]
pub struct ScriptExit(pub u8);
impl fmt::Display for ScriptExit {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "session result exit {}", self.0)
    }
}
impl std::error::Error for ScriptExit {}

struct Outcome {
    status: String,
    code: u8,
    value: Option<Value>,
    error_code: Option<String>,
    retry_at_ms: Option<u64>,
}
impl Outcome {
    fn state(status: &str, code: u8) -> Self {
        Self {
            status: status.into(),
            code,
            value: None,
            error_code: None,
            retry_at_ms: None,
        }
    }

    /// The request is over: the child has no turn left to run, whatever the
    /// verdict was. Waiting, deferred and unknown states stay live because the
    /// caller may still need to resume the original request.
    fn finished(&self) -> bool {
        matches!(
            self.status.as_str(),
            "completed"
                | "invalid_value"
                | "failed"
                | "rejected"
                | "interrupted"
                | "incomplete"
                | "cancelled"
                | "superseded"
        )
    }
}

fn interpret(task: &Value, request_id: &str, kind: ReturnType) -> Option<Outcome> {
    let status = task["status"].as_str().unwrap_or("invalid_receipt");
    if let Some(actual) = task["request_id"].as_str()
        && actual != request_id
    {
        return Some(Outcome::state("invalid_receipt", 65));
    }
    let code = match status {
        "accepted" | "running" | "background" => return None,
        "waiting" | "deferred" => 76,
        "unknown" | "not_received" => 75,
        "cancelled" | "superseded" => 77,
        "failed" | "rejected" | "interrupted" | "incomplete" => 69,
        "completed" => {
            if task["finished"] != true
                || task["request_id"] != request_id
                || task["answer_truncated"] == true
            {
                return Some(Outcome::state("invalid_receipt", 65));
            }
            let Some(value) = task["answer"].as_str().and_then(|s| kind.parse(s)) else {
                return Some(Outcome::state("invalid_value", 65));
            };
            let code = u8::from(matches!(kind, ReturnType::Bool) && value == false);
            return Some(Outcome {
                status: status.into(),
                code,
                value: Some(value),
                error_code: None,
                retry_at_ms: None,
            });
        }
        _ => 65,
    };
    let mut outcome = Outcome::state(status, code);
    if status == "failed" {
        outcome.error_code = task["error_code"].as_str().map(str::to_owned);
        outcome.retry_at_ms = task["retry_at_ms"].as_u64();
    }
    Some(outcome)
}

async fn wait(at: Option<&str>, args: &Args) -> Result<Outcome> {
    let mut client = crate::broker(at).await?;
    let session = if let Some(id) = &args.session {
        crate::resolve(&mut client, id).await?
    } else {
        let Response::Creation { receipt, .. } = client
            .request(Request::GetCreation {
                request_id: args.request_id.clone(),
                resource: None,
            })
            .await?
        else {
            anyhow::bail!("Core did not return a creation receipt")
        };
        let Some(receipt) = receipt else {
            return Ok(Outcome::state("creation_unknown", 75));
        };
        ensure!(
            receipt.intent.request_id == args.request_id,
            "Creation receipt does not match the request"
        );
        match receipt.status.as_str() {
            "ready" => receipt.session,
            "accepted" => return Ok(Outcome::state("creation_pending", 75)),
            "failed" => return Ok(Outcome::state("creation_failed", 69)),
            _ => return Ok(Outcome::state("invalid_receipt", 65)),
        }
    };
    loop {
        let task = crate::session_tasks::control_session(
            &mut client,
            session.clone(),
            Action::Read {
                request_id: Some(args.request_id.clone()),
            },
        )
        .await?;
        if let Some(outcome) = interpret(&task, &args.request_id, args.returns) {
            return Ok(outcome);
        }
        sleep(Duration::from_secs(1)).await;
    }
}

/// Reads the receipt the spawn already produced, or waits for the same request.
/// `release` names the child session to archive once the request is over; a
/// pending, waiting, unknown or timed-out result leaves it open so the caller
/// can still query the original request ID.
pub(crate) async fn after_call(
    at: Option<&str>,
    request_id: String,
    returns: ReturnType,
    timeout_seconds: u64,
    receipt: Value,
    json: bool,
    release: Option<&str>,
) -> Result<()> {
    let args = Args {
        request_id,
        session: None,
        returns,
        timeout: timeout_seconds,
        json,
    };
    let outcome = match interpret(&receipt, &args.request_id, returns) {
        Some(outcome) => outcome,
        None => {
            validate(&args)?;
            wait_outcome(at, &args).await
        }
    };
    if let Some(session) = release.filter(|_| outcome.finished()) {
        match crate::cleanup::archive_quiet(at, session, true).await {
            Ok(()) => eprintln!("[session call] released {session}"),
            Err(error) => eprintln!("[session call] kept {session}: release failed: {error:#}"),
        }
    }
    report(&args, outcome)
}

fn validate(args: &Args) -> Result<()> {
    ensure!(
        texo_proto::agent_session::valid_request_id(&args.request_id),
        "Request ID must contain 1–64 letters, digits, hyphens or underscores"
    );
    if args.session.is_none() {
        let intent = texo_proto::creation::Intent {
            request_id: args.request_id.clone(),
            resource: None,
            workspace: None,
            folder: None,
        };
        ensure!(
            intent.valid(),
            "The initial task requires a creation UUID; provide --session for follow-up tasks"
        );
    }
    Ok(())
}

async fn wait_outcome(at: Option<&str>, args: &Args) -> Outcome {
    let duration = Duration::from_secs(args.timeout);
    match timeout(duration, wait(at, args)).await {
        Ok(Ok(value)) => value,
        Ok(Err(error)) => {
            eprintln!("{error:#}");
            Outcome::state("read_error", 75)
        }
        Err(_) => Outcome::state("timed_out", 75),
    }
}

pub async fn run(at: Option<&str>, args: Args) -> Result<()> {
    validate(&args)?;
    let outcome = wait_outcome(at, &args).await;
    report(&args, outcome)
}

fn report(args: &Args, outcome: Outcome) -> Result<()> {
    if args.json {
        let mut envelope = json!({"version":1,"request_id":args.request_id,"status":outcome.status,"exit_code":outcome.code});
        if let Some(code) = outcome.error_code { envelope["error_code"] = json!(code); }
        if let Some(time) = outcome.retry_at_ms { envelope["retry_at_ms"] = json!(time); }
        if let Some(value) = outcome.value {
            envelope["value"] = value;
        }
        println!("{envelope}");
    } else if let Some(value) = outcome.value {
        if matches!(args.returns, ReturnType::Text) {
            println!("{}", value.as_str().context("expected text")?);
        } else {
            println!("{value}");
        }
    } else if let Some(code) = outcome.error_code {
        eprintln!("{}: {} ({code})", args.request_id, outcome.status);
        if let Some(time) = outcome.retry_at_ms { eprintln!("retry_at_ms={time}"); }
    } else {
        eprintln!("{}: {}", args.request_id, outcome.status);
    }
    if outcome.code == 0 {
        Ok(())
    } else {
        Err(ScriptExit(outcome.code).into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn values_are_strict_and_only_typed_false_has_a_negative_exit() {
        use ReturnType::*;
        for (kind, answer, expected) in [
            (Bool, " true\n", 0),
            (Bool, "false", 1),
            (Bool, "\"false\"", 65),
            (Bool, "true because", 65),
            (Bool, "\x60\x60\x60json\ntrue\n\x60\x60\x60", 65),
            (Number, "-2.5", 0),
            (Integer, "0", 0),
            (Integer, "2.5", 65),
            (String, "\"a\\nb\"", 0),
            (String, "a", 65),
            (Array, "[]", 0),
            (Object, "{}", 0),
            (Object, "null", 65),
            (Null, "null", 0),
            (Json, "false", 0),
            (Text, "多行\n", 0),
        ] {
            let receipt =
                json!({"status":"completed","finished":true,"request_id":"task","answer":answer});
            let out = interpret(&receipt, "task", kind).unwrap();
            assert_eq!(out.code, expected, "{kind:?} {answer}");
            assert_eq!(out.value.is_some(), expected <= 1);
        }
    }

    #[test]
    fn failed_receipts_report_quota_without_parsing_a_boolean() {
        let task = json!({"status":"failed","finished":true,"request_id":"repair","answer":"unfinished",
            "error_code":"quota_exhausted","retry_at_ms":90000});
        let result = interpret(&task, "repair", ReturnType::Bool).unwrap();
        assert_eq!((result.status.as_str(), result.code), ("failed", 69));
        assert_eq!(result.error_code.as_deref(), Some("quota_exhausted"));
        assert_eq!(result.retry_at_ms, Some(90000));
        assert!(result.value.is_none());
        assert_eq!(interpret(&task, "other", ReturnType::Bool).unwrap().code, 65);
    }

    #[test]
    fn only_terminal_receipts_end_the_call() {
        for status in [
            "completed",
            "invalid_value",
            "failed",
            "rejected",
            "interrupted",
            "incomplete",
            "cancelled",
            "superseded",
        ] {
            assert!(Outcome::state(status, 69).finished(), "{status} is final");
        }
        // A caller may still resume these with the original request ID, so the
        // child session must stay open for inspection and further turns.
        for status in [
            "accepted",
            "running",
            "background",
            "waiting",
            "deferred",
            "unknown",
            "not_received",
            "timed_out",
            "read_error",
            "creation_pending",
            "creation_unknown",
            "creation_failed",
            "invalid_receipt",
        ] {
            assert!(!Outcome::state(status, 75).finished(), "{status} is not final");
        }
    }

    #[test]
    fn each_task_state_has_an_explicit_shell_outcome() {
        for (status, code) in [
            ("accepted", None),
            ("running", None),
            ("background", None),
            ("waiting", Some(76)),
            ("deferred", Some(76)),
            ("unknown", Some(75)),
            ("not_received", Some(75)),
            ("cancelled", Some(77)),
            ("superseded", Some(77)),
            ("failed", Some(69)),
            ("rejected", Some(69)),
            ("interrupted", Some(69)),
            ("incomplete", Some(69)),
            ("future_state", Some(65)),
        ] {
            let task = json!({"status":status,"answer":"true"});
            assert_eq!(
                interpret(&task, "task", ReturnType::Bool).map(|v| v.code),
                code,
                "{status}"
            );
        }
        let mut task =
            json!({"status":"completed","request_id":"task","finished":true,"answer":"true"});
        for (name, value) in [
            ("finished", json!(false)),
            ("answer_truncated", json!(true)),
            ("request_id", json!("other")),
            ("answer", Value::Null),
        ] {
            let original = task[name].take();
            task[name] = value;
            assert_eq!(
                interpret(&task, "task", ReturnType::Bool).unwrap().code,
                65,
                "{name}"
            );
            task[name] = original;
        }
    }
}
