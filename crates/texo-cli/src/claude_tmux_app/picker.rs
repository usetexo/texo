//! Drive Claude's own /model picker, including its effort control. Only `s`
//! confirms a change: Enter would also change the user's default settings.
use super::*;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
struct Menu {
    rows: Vec<String>,
    selected: usize,
    active: usize,
    effort: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub(super) struct Check {
    menu: Menu,
    effort: Option<String>,
}

const EFFORTS: [&str; 5] = ["low", "medium", "high", "xhigh", "max"];

fn key(value: &str) -> String {
    value
        .trim()
        .trim_start_matches("claude-")
        .chars()
        .filter(char::is_ascii_alphanumeric)
        .flat_map(char::to_lowercase)
        .collect()
}

fn strip_description(label: &str) -> &str {
    label.split(" · ").next().unwrap_or(label)
}

fn versioned_model(label: &str) -> Option<String> {
    if let Some(id) = label.strip_prefix("claude-") {
        return (!id.is_empty()
            && id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'[' | b']')))
        .then(|| label.to_owned());
    }
    let label = label.strip_prefix("Claude ").unwrap_or(label);
    let (family, version) = label.split_once(' ')?;
    if family.is_empty()
        || !family.bytes().all(|b| b.is_ascii_alphabetic())
        || !version
            .split('.')
            .all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()))
    {
        return None;
    }
    Some(format!(
        "claude-{}-{}",
        family.to_ascii_lowercase(),
        version.replace('.', "-")
    ))
}

impl Menu {
    fn parse(screen: &str) -> Option<Self> {
        // Anchor to the live dialog, not a quoted menu in the conversation.
        // Claude 2.1.327 changed the heading's indentation and moved the
        // adjustment hint from the effort row to the dialog footer.
        let lines: Vec<_> = screen.lines().map(str::trim).collect();
        let title = lines.iter().rposition(|line| *line == "Select model")?;
        let body = &lines[title + 1..];
        let footer = body.iter().rfind(|line| !line.is_empty())?;
        if !footer.contains("s to use this session only") || !footer.contains("Esc to cancel") {
            return None;
        }
        let mut rows = Vec::new();
        let (mut selected, mut active) = (None, None);
        let mut effort = None;
        for &line in body {
            if let Some((level, suffix)) = line.split_once(" effort") {
                // The level must be a standalone control row, not prose in a
                // model description. Older versions put the arrows here.
                if suffix.is_empty() || suffix == " (default)" || suffix.contains("←/→ to adjust")
                {
                    let level = level
                        .trim_start_matches(|c: char| !c.is_ascii_alphabetic())
                        .to_ascii_lowercase();
                    let level = match level.as_str() {
                        "extra high" => "xhigh",
                        s => s,
                    };
                    if EFFORTS.contains(&level) {
                        if effort.is_some() {
                            return None;
                        }
                        effort = Some(level.to_owned());
                    }
                }
            }
            let focused = line.starts_with('❯');
            let row = line.trim_start_matches('❯').trim();
            let Some((number, label)) = row.split_once(". ") else {
                continue;
            };
            let Ok(number) = number.parse::<usize>() else {
                continue;
            };
            if number != rows.len() + 1 {
                return None;
            }
            if focused && selected.replace(rows.len()).is_some() {
                return None;
            }
            if label.contains('✔') && active.replace(rows.len()).is_some() {
                return None;
            }
            rows.push(
                label
                    .replace('✔', "")
                    .split("  ")
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .collect::<Vec<_>>()
                    .join("  "),
            );
        }
        Some(Self {
            rows,
            selected: selected?,
            active: active?,
            effort,
        })
    }

    fn matches(&self, index: usize, model: &str) -> bool {
        // Default mentions another model in its description, but selecting an
        // explicit version must never accidentally select Default.
        if self.rows[index].split_whitespace().next() == Some("Default") {
            return model == "default";
        }
        let target = key(model);
        let label = strip_description(self.rows[index].split("  ").next().unwrap_or_default());
        key(label) == target || self.model_at(index).is_some_and(|id| key(&id) == target)
    }

    fn model_at(&self, index: usize) -> Option<String> {
        let row = &self.rows[index];
        let mut columns = row.split("  ").map(strip_description);
        let label = columns.next()?;
        if label.split_whitespace().next() == Some("Default") {
            let (_, details) = row.split_once("(currently ")?;
            return versioned_model(details.split_once(')')?.0);
        }
        // Some menus use a versioned title and a prose description. Others
        // have a short alias followed by the versioned name.
        versioned_model(label).or_else(|| {
            let alias = label.to_ascii_lowercase();
            if alias.is_empty()
                || !alias
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-')
            {
                return None;
            }
            let versioned = columns.next().and_then(versioned_model).filter(|model| {
                model
                    .strip_prefix("claude-")
                    .and_then(|id| id.strip_prefix(&alias))
                    .is_some_and(|suffix| suffix.starts_with("-"))
            });
            Some(versioned.unwrap_or(alias))
        })
    }
}

impl Pane {
    async fn picker_key(&self, menu: &Menu, key: &str) -> Result<()> {
        let current =
            Menu::parse(&self.screen().await).context("Claude model menu changed; no keys were sent")?;
        if &current != menu {
            bail!("Claude model menu changed; try again");
        }
        self.call(&["send-keys", "-t", "claude", key]).await?;
        Ok(())
    }

    async fn wait_picker(&self, previous: Option<&Menu>, changed: bool) -> Result<Menu> {
        for _ in 0..40 {
            if let Some(menu) = Menu::parse(&self.screen().await) {
                if let Some(previous) = previous {
                    if menu.rows != previous.rows || menu.active != previous.active {
                        bail!("Claude model options changed; try again");
                    }
                    if changed && menu == *previous {
                        tokio::time::sleep(Duration::from_millis(50)).await;
                        continue;
                    }
                }
                return Ok(menu);
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        bail!(
            "Cannot verify Claude model menu; this version may not support session-only switching, or the effort may be unavailable. Use the terminal card"
        )
    }

    async fn wait_composer(&self) -> Result<()> {
        for _ in 0..60 {
            if self.empty_composer().await {
                return Ok(());
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        bail!("Claude has not confirmed the switch; handle the current terminal screen")
    }

    async fn prepare_picker(&self, choice: &PendingSelection) -> Result<Check> {
        if !self.empty_composer().await {
            bail!("Claude is not at the idle input screen; model was not switched");
        }
        self.paste("/model").await?;
        let mut menu = self.wait_picker(None, false).await?;
        let target = if let Some(model) = &choice.model {
            let matches: Vec<_> = (0..menu.rows.len())
                .filter(|&i| menu.matches(i, model))
                .collect();
            if matches.len() != 1 {
                bail!("Claude TUI menu does not contain exactly one selectable model {model}; model was not switched");
            }
            matches[0]
        } else {
            menu.active
        };
        while menu.selected != target {
            let expected = if menu.selected < target {
                menu.selected + 1
            } else {
                menu.selected - 1
            };
            self.picker_key(
                &menu,
                if expected > menu.selected {
                    "Down"
                } else {
                    "Up"
                },
            )
            .await?;
            let next = self.wait_picker(Some(&menu), true).await?;
            if next.selected != expected {
                bail!("Claude model focus did not move as expected; switching stopped");
            }
            menu = next;
        }
        if let Some(target) = &choice.effort {
            let target = EFFORTS
                .iter()
                .position(|e| e == target)
                .context("Unsupported reasoning effort")?;
            for _ in 0..EFFORTS.len() {
                let current = menu
                    .effort
                    .as_ref()
                    .and_then(|e| EFFORTS.iter().position(|v| v == e))
                    .context("This model has no recognized effort selector; switch was not confirmed")?;
                if current == target {
                    break;
                }
                self.picker_key(&menu, if current < target { "Right" } else { "Left" })
                    .await?;
                let next = self.wait_picker(Some(&menu), true).await?;
                if next.selected != menu.selected {
                    bail!("Claude model focus changed; switching stopped");
                }
                menu = next;
            }
            if menu.effort != choice.effort {
                bail!("Claude did not select the requested effort; switch was not confirmed");
            }
        }
        Ok(Check {
            menu,
            effort: choice.effort.clone(),
        })
    }

    pub(super) async fn confirm_picker(&self, check: &Check) -> Result<()> {
        self.picker_key(&check.menu, "s").await
    }

    pub(super) async fn verify_picker(&self, check: &Check) -> Result<(String, Option<String>)> {
        if !self.empty_composer().await {
            bail!("Claude has not returned to the idle input screen");
        }
        // Reopen the picker to read the active checkmark and actual effort.
        // Sending a key successfully is not evidence that Claude applied it.
        self.paste("/model").await?;
        let actual = self.wait_picker(None, false).await?;
        let valid = actual.rows == check.menu.rows
            && actual.active == check.menu.selected
            && check
                .effort
                .as_ref()
                .is_none_or(|e| actual.effort.as_ref() == Some(e));
        self.picker_key(&actual, "Escape").await?;
        self.wait_composer().await?;
        if !valid {
            bail!("Claude's actual model or effort differs from the selection; check its environment variables or permission limits");
        }
        let model = actual
            .model_at(actual.active)
            .context("Cannot recognize Claude's selected model name")?;
        Ok((model, actual.effort))
    }

    pub(super) async fn prepare_selection(&self, choice: &PendingSelection) -> Result<Check> {
        let result = self.prepare_picker(choice).await;
        // Cancel only a recognized picker. Unknown confirmations and login
        // pages remain available for the user's explicit terminal interaction.
        if result.is_err() {
            if let Some(menu) = Menu::parse(&self.screen().await) {
                let _ = self.picker_key(&menu, "Escape").await;
            }
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    const SCREEN: &str = "\n   Select model\n   Switch between Claude models.\n\n     1. Default (recommended)  Use the default model (currently Opus 5.5) · billing\n     2. Opus                  Opus 5.5 · Best\n   ❯ 3. Sonnet ✔              Sonnet 5.5 · Efficient\n\n   ● High effort ←/→ to adjust\n\n   Enter to set as default · s to use this session only · Esc to cancel\n";

    // Captured from real Claude Code 2.1.327 with isolated configuration and
    // no model request. The effort hint now lives on a separate footer row.
    const SCREEN_2_1_327: &str = "\n  Select model\n  Your pick is the default for new sessions. For other models, use --model.\n\n  ❯ 1. Default (recommended) ✔  Use the default model (currently Opus 5.5) · $4/$20 per Mtok\n    2. Opus                     Opus 5.5 · Best for everyday, complex tasks · $4/$20 per Mtok\n    3. Fable                    Fable 5.2 · Most capable for your hardest and longest-running tasks · $8/$40 per Mtok\n    4. Sonnet                   Sonnet 5.5 · Efficient for routine tasks · $2/$10 per Mtok\n    5. Haiku                    Haiku 5.5 · Fastest for quick answers · $0.10/$0.50 per Mtok ($0.50/$2.50 for prompts\n                                over 100k)\n\n  ◐ Medium effort (default)\n\n  ←/→ to adjust · s to use this session only · Enter to save · Esc to cancel\n\n";

    #[test]
    fn versioned_menu_label_takes_precedence_over_the_description() {
        let screen = SCREEN
            .replace(
                "Opus                  Opus 5.5 · Best",
                "Opus 5.5 ✔           for complex work and everyday tasks",
            )
            .replace("❯ 3. Sonnet ✔", "❯ 3. Sonnet");
        let menu = Menu::parse(&screen).unwrap();
        assert_eq!(
            menu.model_at(menu.active).as_deref(),
            Some("claude-opus-5-5")
        );
        assert!(menu.matches(1, "claude-opus-5-5"));
        assert!(!menu.matches(1, "for complex work and everyday tasks"));
    }

    #[test]
    fn reads_current_claude_layout_with_separate_effort_hint() {
        let menu = Menu::parse(SCREEN_2_1_327).unwrap();
        assert_eq!(menu.rows.len(), 5);
        assert_eq!(menu.selected, 0);
        assert_eq!(menu.active, 0);
        assert_eq!(menu.effort.as_deref(), Some("medium"));
        assert_eq!(
            menu.model_at(menu.active).as_deref(),
            Some("claude-opus-5-5")
        );
        assert!(menu.matches(3, "claude-sonnet-5-5"));
        assert!(!menu.matches(0, "claude-opus-5-5"));
        for (display, expected) in [("High", "high"), ("xHigh", "xhigh"), ("Max", "max")] {
            let screen =
                SCREEN_2_1_327.replace("Medium effort (default)", &format!("{display} effort"));
            assert_eq!(
                Menu::parse(&screen).unwrap().effort.as_deref(),
                Some(expected)
            );
        }
    }

    #[test]
    fn rejects_historical_or_ambiguous_current_layout() {
        for screen in [
            format!(
                "{SCREEN_2_1_327}\n────────────────────\n❯ \n────────────────────\n? for shortcuts\n"
            ),
            SCREEN_2_1_327.replace("s to use this session only · ", ""),
            SCREEN_2_1_327.replace(
                "◐ Medium effort (default)",
                "◐ Medium effort (default)\n● High effort",
            ),
            SCREEN_2_1_327.replace("4. Sonnet", "6. Sonnet"),
        ] {
            assert!(Menu::parse(&screen).is_none());
        }
    }

    #[test]
    fn reads_focus_active_model_and_effort_without_matching_default_description() {
        let menu = Menu::parse(SCREEN).unwrap();
        assert_eq!(menu.selected, 2);
        assert_eq!(menu.active, 2);
        assert_eq!(menu.effort.as_deref(), Some("high"));
        assert_eq!(
            menu.model_at(menu.active).as_deref(),
            Some("claude-sonnet-5-5")
        );
        assert!(menu.matches(1, "claude-opus-5-5"));
        assert!(menu.matches(1, "opus"));
        assert!(!menu.matches(0, "claude-opus-5-5"));
        assert!(!menu.matches(1, "claude-opus-5"));
        assert!(!menu.matches(1, "claude-opus-5-5[1m]"));
    }

    #[test]
    fn rejects_incomplete_changed_or_persistent_only_menus() {
        for screen in [
            SCREEN.replace("s to use this session only", ""),
            SCREEN.replace("3. Sonnet", "4. Sonnet"),
            SCREEN.replace(" ✔", ""),
            SCREEN.replace("   ❯ 3.", "     3."),
        ] {
            assert!(Menu::parse(&screen).is_none());
        }
        let menu = Menu::parse(&SCREEN.replace("High effort", "Extra high effort")).unwrap();
        assert_eq!(menu.effort.as_deref(), Some("xhigh"));
    }

    #[tokio::test]
    async fn stall_regression_picker_finishes_despite_stale_busy_and_ready_flags() {
        use std::sync::{Arc, Mutex};
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = observe::tests::bridge(dir.path(), sink.clone()).await;
        let idle = "────────────────────\n❯ \n────────────────────\n? for shortcuts\n2,1\n";
        std::fs::write(dir.path().join("idle"), idle).unwrap();
        std::fs::write(dir.path().join("menu"), SCREEN).unwrap();
        std::fs::write(&b.pane.bin, "#!/bin/sh\ncd \"$(dirname \"$0\")\"\necho \"$*\" >> calls\ncase \"$5\" in\ncapture-pane) if [ -f picking ]; then cat menu; else cat idle; fi ;;\nload-buffer) cat > pasted ;;\nsend-keys) case \"$8\" in Enter) touch picking ;; Escape) rm -f picking ;; esac ;;\nesac\n").unwrap();
        std::fs::set_permissions(&b.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        b.running = true;
        b.record.ready = false;
        b.record.selection = Some(PendingSelection { model: Some("claude-sonnet-5-5".into()), ..Default::default() });
        b.record.selection_check = Some(Check { menu: Menu::parse(SCREEN).unwrap(), effort: None });
        b.pending.insert("approval".into(), json!({}));
        b.apply_selection().await.unwrap();
        assert!(!dir.path().join("calls").exists(), "JSON approvals keep their authority");
        b.pending.clear();
        std::fs::write(dir.path().join("picking"), "").unwrap();
        b.apply_selection().await.unwrap();
        assert!(b.record.selection_check.is_some(), "never send keys into an active dialog");
        std::fs::remove_file(dir.path().join("picking")).unwrap();
        std::fs::remove_file(dir.path().join("calls")).unwrap();
        b.record.json_observation = true;
        b.observe_screen().await.unwrap();
        assert!(dir.path().join("calls").exists(), "inflight readback requests a fresh pane observation");
        b.apply_selection().await.unwrap();
        assert!(b.record.selection.is_none(), "an already-confirmed picker must reach readback");
        assert!(b.record.selection_check.is_none());
        assert_eq!(b.record.model.as_deref(), Some("claude-sonnet-5-5"));
        assert!(b.record.ready, "verified selection completion must restore ready");
        assert!(b.running, "picker readback alone cannot complete a model turn");
        let calls = std::fs::read_to_string(dir.path().join("calls")).unwrap();
        assert!(calls.contains("Escape"));
        assert!(!calls.contains("claude s"), "never confirm the selection twice");
    }

    #[tokio::test]
    async fn selection_failure_and_cancel_request_settle_check_without_forcing_ready() {
        use std::sync::{Arc, Mutex};
        let dir = tempfile::tempdir().unwrap();
        let sink = Arc::new(Mutex::new(Vec::new()));
        let mut b = observe::tests::bridge(dir.path(), sink).await;
        let idle = "────────────────────\n❯ \n────────────────────\n? for shortcuts\n2,1\n";
        std::fs::write(dir.path().join("idle"), idle).unwrap();
        // Capture-pane returns idle; /model never opens a picker so prepare_selection fails.
        std::fs::write(
            &b.pane.bin,
            "#!/bin/sh\ncd \"$(dirname \"$0\")\"\ncase \"$5\" in\ncapture-pane) cat idle ;;\nload-buffer) cat >/dev/null ;;\n*) exit 0 ;;\nesac\n",
        )
        .unwrap();
        std::fs::set_permissions(&b.pane.bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        b.record.terminal = true;
        b.record.json_observation = true;
        b.record.ready = true;
        b.record.selection = Some(PendingSelection { model: Some("claude-sonnet-5-5".into()), ..Default::default() });
        // verify_picker error path: selection_check is present, picker never opens.
        b.record.selection_check = Some(Check { menu: Menu::parse(SCREEN).unwrap(), effort: None });
        b.apply_selection().await.unwrap();
        assert!(!b.record.ready, "failed selection must not blindly claim ready");
        assert_eq!(b.record.screen_check, Some(lifecycle::Check::Settle));

        // cancel_selection also schedules a settle check so observe_screen can recover ready.
        b.record.screen_check = None;
        b.record.selection = Some(PendingSelection { model: Some("claude-sonnet-5-5".into()), ..Default::default() });
        b.record.selection_check = Some(Check { menu: Menu::parse(SCREEN).unwrap(), effort: None });
        b.cancel_selection().await.unwrap();
        assert!(!b.record.ready);
        assert_eq!(b.record.screen_check, Some(lifecycle::Check::Settle));
    }
}
