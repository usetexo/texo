//! Explicitly registered ongoing work, independent of individual answer turns.
//! This is scheduling metadata, never new authorization or evidence of completion.
use anyhow::{Context, Result, bail};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Clone, Serialize, Deserialize)]
pub struct Activity {
    pub objective: String,
    pub stop_condition: String,
    pub interval_seconds: u64,
    pub state: String,
    pub next_wake_at_ms: Option<u64>,
    pub updated_at_ms: u64,
    pub last_observation: String,
    #[serde(default)]
    pub resume_after_user_messages: usize,
    #[serde(default)]
    pub command_ids: Vec<String>,
}
pub fn definition() -> Value {
    json!({"type":"function","function":{"name":"activity","description":"Register and manage ongoing work the user requested, such as monitoring a release. start requires objective, stop_condition and interval_seconds. wait saves a bounded observation and schedules the next model wake without shell sleep or model polling. Status questions do not end an activity. complete requires an evidence-based reason; stop cancels future wakes. Neither scheduling nor a declared stop condition grants permission to commands or external actions. Do not start for ordinary questions or invent a recurring task. The execution host must remain running; restart retains the activity but suspends automatic wakes until the user resumes it.","parameters":{"type":"object","properties":{
        "action":{"type":"string","enum":["start","wait","status","stop","complete","resume"]},
        "objective":{"type":"string","minLength":1,"maxLength":2000},
        "stop_condition":{"type":"string","minLength":1,"maxLength":2000},
        "interval_seconds":{"type":"integer","minimum":1,"maximum":3600},
        "observation":{"type":"string","maxLength":2000},
        "reason":{"type":"string","minLength":1,"maxLength":2000}},"required":["action"],"additionalProperties":false}}})
}
pub fn update(saved: &mut Option<Activity>, args: &Value) -> Result<Value> {
    let now = crate::trace::now_ms() as u64;
    match args["action"].as_str().context("Missing activity action")? {
        "start" => {
            if saved
                .as_ref()
                .is_some_and(|a| matches!(a.state.as_str(), "running" | "waiting" | "suspended"))
            {
                bail!("An activity already exists; stop or complete it before replacing it");
            }
            *saved = Some(Activity {
                objective: args["objective"]
                    .as_str()
                    .context("Missing objective")?
                    .into(),
                stop_condition: args["stop_condition"]
                    .as_str()
                    .context("Missing stop_condition")?
                    .into(),
                interval_seconds: args["interval_seconds"]
                    .as_u64()
                    .filter(|n| (1..=3600).contains(n))
                    .context("interval_seconds must be 1–3600")?,
                state: "running".into(),
                next_wake_at_ms: None,
                updated_at_ms: now,
                last_observation: String::new(),
                resume_after_user_messages: 0,
                command_ids: vec![],
            });
        }
        "status" => {}
        "wait" | "resume" => {
            let a = saved.as_mut().context("No ongoing activity")?;
            if matches!(a.state.as_str(), "stopped" | "completed") {
                bail!("Activity is no longer active");
            }
            if a.state == "suspended" && args["action"] != "resume" {
                bail!("User must resume the suspended activity");
            }
            if let Some(text) = args["observation"].as_str() {
                a.last_observation = text.into();
            }
            a.state = "waiting".into();
            a.updated_at_ms = now;
            a.next_wake_at_ms = Some(now + a.interval_seconds * 1000);
        }
        action @ ("stop" | "complete") => {
            let a = saved.as_mut().context("No ongoing activity")?;
            let reason = args["reason"]
                .as_str()
                .filter(|s| !s.trim().is_empty())
                .context("Explain why the activity stopped or completed")?;
            a.state = if action == "stop" {
                "stopped"
            } else {
                "completed"
            }
            .into();
            a.last_observation = reason.into();
            a.next_wake_at_ms = None;
            a.updated_at_ms = now;
        }
        _ => bail!("Unknown activity action"),
    }
    Ok(
        json!({"ok":true,"activity":saved,"assessment_source":"model","message":"Activity state is scheduling metadata, not verified service health or new authorization."}),
    )
}
impl Activity {
    pub fn schedule(&mut self) {
        if self.state == "running" {
            self.state = "waiting".into();
            self.next_wake_at_ms =
                Some(crate::trace::now_ms() as u64 + self.interval_seconds * 1000);
        }
    }
    pub fn due(&mut self, now: u64) -> bool {
        if self.state == "waiting" && self.next_wake_at_ms.is_some_and(|at| at <= now) {
            self.state = "running".into();
            self.next_wake_at_ms = None;
            self.updated_at_ms = now;
            true
        } else {
            false
        }
    }
    pub fn suspend(&mut self) {
        if matches!(self.state.as_str(), "running" | "waiting") {
            self.state = "suspended".into();
            self.next_wake_at_ms = None;
        }
    }
}
