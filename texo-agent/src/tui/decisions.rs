use super::{Action, Panel};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};

struct Form {
    questions: Vec<Value>,
    answers: BTreeMap<String, String>,
    sent: bool,
}
impl Form {
    fn current(&self) -> Option<&Value> {
        self.questions.iter().find(|q| {
            q["id"]
                .as_str()
                .is_some_and(|id| !self.answers.contains_key(id))
        })
    }
    fn describe(&self) -> Option<String> {
        let q = self.current()?;
        let options = q["options"]
            .as_array()?
            .iter()
            .enumerate()
            .map(|(i, o)| {
                format!(
                    "{} · {} {}",
                    i + 1,
                    o["label"].as_str().unwrap_or(""),
                    o["description"].as_str().unwrap_or("")
                )
            })
            .collect::<Vec<_>>()
            .join("\n");
        Some(format!(
            "{}\n{}\n{} · + text for Other · /skip to cancel",
            q["question"].as_str()?,
            options,
            if q["multi_select"] == true {
                "Pick numbers separated by commas"
            } else {
                "Pick one number"
            }
        ))
    }
    fn answer(&mut self, line: &str) -> Result<()> {
        let q = self.current().context("No open question")?;
        let (picks, other) = line
            .split_once('+')
            .map_or((line, None), |(p, o)| (p, Some(o.trim())));
        let options = q["options"].as_array().context("Missing choices")?;
        let mut labels = Vec::new();
        if !picks.trim().is_empty() {
            for n in picks.split(',') {
                let i: usize = n
                    .trim()
                    .parse()
                    .context("Enter a choice number or + custom text")?;
                let label = options
                    .get(i.checked_sub(1).context("Invalid choice")?)
                    .and_then(|o| o["label"].as_str())
                    .context("Invalid choice")?;
                if !labels.contains(&label) {
                    labels.push(label)
                }
            }
        }
        if let Some(s) = other {
            ensure!(!s.is_empty(), "Enter the custom answer");
            labels.push(s);
        }
        ensure!(
            !labels.is_empty() && (q["multi_select"] == true || labels.len() == 1),
            "Choose a valid answer"
        );
        self.answers.insert(
            q["id"].as_str().context("Missing question ID")?.into(),
            labels.join(", "),
        );
        Ok(())
    }
}

#[derive(Default)]
pub struct Decisions {
    forms: BTreeMap<String, Form>,
    approvals: BTreeSet<String>,
    focus: Option<String>,
}

impl Panel for Decisions {
    fn focus(&self) -> Option<&str> {
        self.focus.as_deref()
    }
    fn event(&mut self, e: &Value) -> Option<String> {
        let request = e["request_id"].as_str().unwrap_or("");
        let approval = e["approval_id"].as_str().unwrap_or("");
        match e["type"].as_str()? {
            "user_input_required" => {
                self.forms.insert(
                    request.into(),
                    Form {
                        questions: e["questions"].as_array()?.clone(),
                        answers: Default::default(),
                        sent: false,
                    },
                );
                if self.focus.is_none() {
                    self.focus = Some(request.into());
                }
                Some(format!(
                    "Question {request}\n{}",
                    self.forms[request].describe()?
                ))
            }
            "user_input_resolved" => {
                self.forms.remove(request);
                if self.focus.as_deref() == Some(request) {
                    self.focus = self.forms.keys().next().cloned();
                }
                self.focus.as_ref().and_then(|id| self.forms[id].describe())
            }
            "approval_required" => {
                self.approvals.insert(approval.into());
                Some(format!(
                    "{} {}\n/allow {approval} · /allow-session {approval} · /deny {approval}",
                    e["name"].as_str().unwrap_or(""),
                    e["summary"].as_str().unwrap_or("")
                ))
            }
            "approval_resolved" => {
                self.approvals.remove(approval);
                None
            }
            "turn_failed" | "turn_cancelled" | "turn_completed" | "session_started" => {
                *self = Self::default();
                None
            }
            _ => None,
        }
    }
    fn action(&mut self, line: &str) -> Result<Option<Action>> {
        let (cmd, id) = line.split_once(' ').unwrap_or((line, ""));
        let decision = match cmd {
            "/allow" => Some("allow_once"),
            "/deny" => Some("deny"),
            "/allow-session" => Some("allow_session"),
            _ => None,
        };
        if let Some(decision) = decision {
            ensure!(
                self.approvals.contains(id),
                "Use the exact pending approval ID"
            );
            return Ok(Some(Action::Send(
                json!({"type":"approval","approval_id":id,"decision":decision}),
            )));
        }
        if cmd == "/question" {
            let form = self.forms.get(id).context("Unknown question request")?;
            let description = form.describe().context("Waiting for receipt")?;
            self.focus = Some(id.into());
            return Ok(Some(Action::Show(description)));
        }
        let Some(id) = self.focus.clone() else {
            return Ok(None);
        };
        let form = self.forms.get_mut(&id).context("Expired question")?;
        if line.starts_with('/') && line != "/skip" {
            return Ok(None);
        }
        if form.sent {
            bail!("Waiting for question receipt")
        }
        let cancelled = line == "/skip";
        if !cancelled {
            form.answer(line)?;
            if let Some(next) = form.describe() {
                return Ok(Some(Action::Show(next)));
            }
        }
        form.sent = true;
        Ok(Some(Action::Send(
            json!({"type":"user_input","request_id":id,"answers":if cancelled {json!({})}else{json!(form.answers)},"cancelled":cancelled}),
        )))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn scoped_answers_and_approvals() {
        let mut p = Decisions::default();
        for id in ["a", "b"] {
            p.event(&json!({"type":"user_input_required","request_id":id,"questions":[{"id":"one","question":"Q","options":[{"label":"A"}]},{"id":"two","question":"Q","multi_select":true,"options":[{"label":"B"},{"label":"C"}]}]}));
        }
        let Some(Action::Show(_)) = p.action("1").unwrap() else {
            panic!()
        };
        let Some(Action::Send(answer)) = p.action("1,2 + D").unwrap() else {
            panic!()
        };
        assert_eq!(
            answer,
            json!({"type":"user_input","request_id":"a","answers":{"one":"A","two":"B, C, D"},"cancelled":false})
        );
        p.action("/question b").unwrap();
        let Some(Action::Send(cancel)) = p.action("/skip").unwrap() else {
            panic!()
        };
        assert_eq!(cancel["request_id"], "b");
        assert_eq!(cancel["cancelled"], true);
        assert_eq!(p.forms["a"].answers.len(), 2);
        p.event(&json!({"type":"approval_required","approval_id":"old"}));
        p.event(&json!({"type":"approval_resolved","approval_id":"old"}));
        p.event(&json!({"type":"approval_required","approval_id":"new"}));
        assert!(p.action("/allow old").is_err());
        assert!(p.action("/allow").is_err());
    }
}
