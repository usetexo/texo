//! Small, conservative adapters for interactive screens. Unknown layouts stay
//! available as terminal text; never infer an approval from terminal wording.

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum State {
    Busy,
    Idle,
    Interaction,
    Unknown,
}

/// Inspect the live terminal UI, not scrollback or arbitrary conversation words.
/// No timeout is evidence of completion: unfamiliar layouts stay unknown.
pub(super) fn state(screen: &str) -> State {
    let rows: Vec<_> = screen
        .lines()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    if rows.is_empty() {
        return State::Unknown;
    }
    if theme_screen(screen).is_some() {
        return State::Interaction;
    }
    if browser_setup(screen) { return State::Interaction; }
    if skill_initializing(screen) { return State::Busy; }
    // Claude's auto-mode wizard focuses unnumbered fields, including a
    // Continue row. The live footer and all labels distinguish it from prose.
    let auto_rows = rows
        .iter()
        .rposition(|row| *row == "Teach auto mode about your environment?")
        .map(|index| &rows[index..])
        .unwrap_or(&[]);
    if rows.last().is_some_and(|row| {
        let s = row.to_ascii_lowercase();
        s.contains("to change") && s.contains("enter to continue") && s.contains("esc to cancel")
    }) && [
        "Teach auto mode about your environment?",
        "How you use Claude here",
        "Also scan shell history",
        "Also scan your other repos",
        "Continue",
    ]
    .iter()
    .all(|name| auto_rows.iter().any(|row| row.contains(name)))
        && auto_rows
            .iter()
            .filter(|row| row.starts_with('❯') || row.starts_with('›') || row.starts_with('>'))
            .count()
            == 1
    {
        return State::Interaction;
    }
    let is_numbered_focus = |row: &str| {
        let Some(rest) = row.strip_prefix('❯').or_else(|| row.strip_prefix('>')) else {
            return false;
        };
        let rest = rest.trim_start();
        let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
        digits > 0 && (rest[digits..].starts_with(". ") || rest[digits..].starts_with(") "))
    };
    let is_interactive_footer = |row: &str| {
        let s = row.to_ascii_lowercase();
        [
            "enter to select",
            "enter to confirm",
            "esc to cancel",
            "esc to go back",
            "tab to switch",
            "space to select",
            "type your answer",
            "select an option",
        ]
        .iter()
        .any(|hint| s.contains(hint))
    };
    let is_interrupt_hint = |row: &str| {
        let s = row.to_ascii_lowercase();
        s.contains("esc to interrupt")
            || s.contains("ctrl+c to interrupt")
            || s.contains("escape to interrupt")
    };
    let is_action_focus = |scope: &[&str]| {
        rows.last().is_some_and(|row| {
            let row = row.to_ascii_lowercase();
            row.contains("enter to select") && row.contains("esc to cancel")
        }) && scope.iter().any(|row| {
            row.strip_prefix('❯')
                .or_else(|| row.strip_prefix('>'))
                .is_some_and(|label| matches!(label.trim(), "Next" | "Submit" | "Chat about this"))
        })
    };
    // A bordered live composer (`divider` immediately above `❯ ...` and closed
    // by a `divider` near the bottom) holds user draft text, which may begin
    // with digits ("1/2", "1. ...") or quote UI wording. Inspect only the UI
    // outside those borders for dialogs, footers and busy indicators.
    let window_start = rows.len().saturating_sub(12);
    let bordered_composer = (window_start..rows.len())
        .rev()
        .find(|&bottom| divider(rows[bottom]))
        .and_then(|bottom| {
            let top = (0..bottom).rev().find(|&i| divider(rows[i]))?;
            (top + 1 < bottom
                && (rows[top + 1].starts_with('❯') || rows[top + 1].starts_with('>')))
            .then_some((top, bottom))
        });
    if let Some((top, bottom)) = bordered_composer {
        let below = &rows[bottom + 1..];
        if below.iter().any(|row| is_numbered_focus(row))
            || is_action_focus(below)
            || below.iter().any(|row| is_interactive_footer(row))
        {
            return State::Interaction;
        }
        let above = &rows[top.saturating_sub(8)..top];
        if below.iter().any(|row| is_interrupt_hint(row))
            || above
                .iter()
                .any(|row| is_interrupt_hint(row) || spinner(row))
        {
            return State::Busy;
        }
        return State::Idle;
    }
    let footer: Vec<_> = rows.iter().rev().take(12).copied().collect();
    let prompt = footer.iter().position(|row| {
        (row.starts_with('❯') || row.starts_with('>')) && !is_numbered_focus(row)
    });
    let numbered_focus = footer.iter().enumerate().any(|(index, row)| {
        prompt.is_none_or(|prompt| index < prompt) && is_numbered_focus(row)
    });
    let interactive_footer = footer.iter().any(|row| is_interactive_footer(row));
    // A focused numbered menu distinguishes a dialog from a numbered reply.
    // Multiselect Next/Submit and preview Chat are unnumbered focus rows,
    // not the composer. Require the *live* footer so old dialog wording above
    // an ordinary prompt cannot turn a typed "Submit" into a waiting state.
    let action_focus = is_action_focus(&footer);
    if numbered_focus || action_focus || (interactive_footer && prompt.is_none()) {
        return State::Interaction;
    }
    if footer.iter().any(|row| is_interrupt_hint(row)) {
        return State::Busy;
    }
    // The composer stays visible while Claude works. Require its surrounding
    // borders and absence of a running spinner in the footer before calling idle.
    if let Some(prompt) = prompt {
        let borders = footer.iter().filter(|row| divider(row)).count();
        if borders >= 2 {
            if footer.iter().skip(prompt + 1).any(|row| spinner(row)) {
                return State::Busy;
            }
            return State::Idle;
        }
    }
    State::Unknown
}

fn divider(row: &str) -> bool {
    row.chars().take(8).count() == 8
        && row
            .chars()
            .all(|c| matches!(c, '─' | '━' | '╌' | '═' | '-' | ' '))
}

/// Background work does not keep the foreground turn open. Read only the live
/// task manager footer below the composer; prose, old completion summaries and
/// typed drafts are not evidence of a running task. Unknown footers cannot clear
/// a previously observed background state.
pub(super) fn background_work(screen: &str) -> Option<bool> {
    let rows: Vec<_> = screen.lines().map(str::trim).filter(|s| !s.is_empty()).collect();
    let prompt = rows.iter().rposition(|row| row.starts_with('❯') || row.starts_with('>'))?;
    if prompt == 0 || !divider(rows[prompt - 1]) { return None; }
    let end = rows[prompt + 1..].iter().position(|row| divider(row))? + prompt + 1;
    let footer = &rows[end + 1..];
    for row in footer {
        let parts: Vec<_> = row.split('·').map(str::trim).collect();
        if parts.last() != Some(&"↓ to manage") { continue; }
        let mut found = false;
        let mut running = false;
        for part in &parts[..parts.len() - 1] {
            let words: Vec<_> = part.split_whitespace().collect();
            if words.len() == 2 && matches!(words[1], "shell" | "shells" | "agent" | "agents" | "task" | "tasks")
                && let Ok(count) = words[0].parse::<u32>()
            {
                found = true;
                running |= count > 0;
            }
        }
        if found { return Some(running); }
        return None;
    }
    footer.iter().any(|row| row.contains("? for shortcuts") || row.ends_with("auto mode on")
        || row.ends_with("bypass permissions on") || row.ends_with("accept edits on"))
        .then_some(false)
}

/// Only an empty, bordered live composer can receive mid-turn text. Checking
/// the whole input region also excludes wrapped drafts and pasted placeholders.
pub(super) fn can_steer(screen: &str) -> bool {
    if state(screen) != State::Busy {
        return false;
    }
    let rows: Vec<_> = screen.lines().map(str::trim).filter(|s| !s.is_empty()).collect();
    let Some(prompt) = rows.iter().rposition(|row| row.starts_with('❯')) else {
        return false;
    };
    let input = rows[prompt].strip_prefix('❯').unwrap().trim();
    prompt > 0 && prompt + 1 < rows.len()
        && divider(rows[prompt - 1])
        && matches!(input, "" | "Press up to edit queued messages")
        && divider(rows[prompt + 1])
}

fn browser_setup(screen: &str) -> bool {
    let rows: Vec<_> = screen.lines().map(str::trim).filter(|r| !r.is_empty()).collect();
    let Some(title) = rows.iter().rposition(|r| *r == "Claude wants to use your browser") else { return false; };
    let names = ["Install extension", "Not now", "Don't ask again"];
    let mut option = 0;
    let mut focused = 0;
    for row in &rows[title + 1..] {
        let selected = row.starts_with("❯ ") || row.starts_with("› ") || row.starts_with("> ");
        let value = if selected { row.chars().skip(1).collect::<String>().trim().to_owned() } else { (*row).to_owned() };
        if option < 3 && value.strip_prefix(names[option]).is_some_and(|rest| rest.starts_with("  ") && !rest.trim().is_empty()) {
            option += 1;
            focused += usize::from(selected);
        } else if option > 0 { return false; }
    }
    option == 3 && focused == 1 && rows[title + 1..].iter().any(|r| r.starts_with("This task could use your Chrome browser."))
}

fn skill_initializing(screen: &str) -> bool {
    let rows: Vec<_> = screen.lines().map(str::trim).filter(|r| !r.is_empty()).collect();
    if rows.len() < 2 { return false; }
    let last = rows[rows.len() - 1];
    let Some(detail) = last.strip_prefix('⎿').or_else(|| last.strip_prefix('└')) else { return false; };
    if !matches!(detail.trim(), "Initializing…" | "Initializing...") { return false; }
    let skill = rows[rows.len() - 2].replace(['\u{fe0f}', '\u{fe0e}'], "");
    let skill = skill.strip_prefix("⏺ ").unwrap_or(&skill);
    skill.strip_prefix("Skill(").and_then(|s| s.strip_suffix(')')).is_some_and(|name|
        !name.is_empty() && name.bytes().all(|b| b.is_ascii_alphanumeric() || b"_./:-".contains(&b)))
}

fn spinner(row: &str) -> bool {
    row.chars()
        .next()
        .is_some_and(|c| matches!(c, '✢' | '✳' | '✶' | '✻' | '✽' | '✴'))
        && (row.contains('…') || row.contains("...") || row.contains("tokens"))
}

const THEMES: [(&str, &str, &str); 7] = [
    ("auto", "Auto (match terminal)", "Follow terminal"),
    ("dark", "Dark mode", "Dark"),
    ("light", "Light mode", "Light"),
    (
        "dark-colorblind",
        "Dark mode (colorblind-friendly)",
        "Dark (colorblind friendly)",
    ),
    (
        "light-colorblind",
        "Light mode (colorblind-friendly)",
        "Light (colorblind friendly)",
    ),
    (
        "dark-ansi",
        "Dark mode (ANSI colors only)",
        "Dark (ANSI colors only)",
    ),
    (
        "light-ansi",
        "Light mode (ANSI colors only)",
        "Light (ANSI colors only)",
    ),
];

#[derive(Debug, PartialEq)]
pub(super) struct ThemeScreen {
    pub options: Vec<usize>,
    pub selected: usize,
}

pub(super) fn theme_screen(screen: &str) -> Option<ThemeScreen> {
    let (_, menu) =
        screen.rsplit_once("Choose the text style that looks best with your terminal")?;
    let mut options = Vec::new();
    let mut selected = None;
    for line in menu.lines().take(16) {
        let line = line.trim();
        if line.is_empty() || line.starts_with("To change this later,") {
            continue;
        }
        let label = line.trim_start_matches(['❯', '✔', '✓', ' ']);
        let Some(index) = THEMES.iter().position(|(_, english, _)| *english == label) else {
            break;
        };
        if line.starts_with('❯') {
            if selected.is_some() {
                return None;
            }
            selected = Some(options.len());
        }
        options.push(index);
    }
    // Accept the known six-option and seven-option menus only. A partial or
    // changed menu must not turn a native click into the wrong terminal choice.
    if options != [0, 1, 2, 3, 4, 5, 6] && options != [1, 2, 3, 4, 5, 6] {
        return None;
    }
    Some(ThemeScreen {
        options,
        selected: selected?,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn background_work_uses_only_the_live_task_manager_footer() {
        let screen = "⏺ Still rendering.\n✻ Baked for 20s · done 1:40 PM · 1 shell still running\n────────────────────\n❯ 好，出来了告诉我\n────────────────────\n⏵⏵ auto mode on · 1 shell · ↓ to manage";
        assert_eq!(state(screen), State::Idle, "background work is not a foreground turn");
        assert_eq!(background_work(screen), Some(true));
        assert_eq!(background_work(&screen.replace("1 shell ·", "2 shells · 1 agent ·")), Some(true));
        let done = screen.replace(" · 1 shell · ↓ to manage", "");
        assert_eq!(background_work(&done), Some(false), "old summaries cannot keep it busy");
        assert_eq!(background_work(&done.replace("❯ 好，出来了告诉我", "❯ 1 shell · ↓ to manage")), Some(false));
        assert_eq!(background_work(&screen.replace("⏵⏵ auto mode on · 1 shell · ↓ to manage", "future footer")), None);
        assert_eq!(background_work(&screen.replace("1 shell · ↓ to manage", "future jobs · ↓ to manage")), None);
        assert_eq!(background_work("1 shell · ↓ to manage"), None);
    }

    #[test]
    fn auto_mode_setup_is_a_live_interaction_not_an_idle_prompt() {
        let raw = include_str!(
            "../../../../app/Tests/TexoCoreTests/Fixtures/ClaudeSetup/auto-mode-setup.txt"
        );
        assert_eq!(state(raw), State::Interaction);
        assert_eq!(
            state(&format!("❯ old conversation\n{raw}")),
            State::Interaction
        );
        let submit = raw
            .replace("❯ Also scan shell history", "  Also scan shell history")
            .replace("  Continue", "❯ Continue");
        assert_eq!(state(&submit), State::Interaction);
        let idle = format!(
            "{raw}\n────────────────────\n❯ Continue\n────────────────────\n? for shortcuts"
        );
        assert_eq!(state(&idle), State::Idle);
    }

    #[test]
    fn work_wait_and_idle_require_live_ui_evidence() {
        let idle = "⏺ Finished.\n────────────────────\n❯ \n────────────────────\n  ? for shortcuts";
        assert_eq!(state(idle), State::Idle);
        assert_eq!(state(&idle.replace("❯ ", "❯ 1/2")), State::Idle);
        assert_eq!(state(&idle.replace("❯ ", "❯ 1. Explain this")), State::Idle);
        assert_eq!(state(&idle.replace("❯ ", "❯ 2026-11-22 report")), State::Idle);
        assert_eq!(state(&idle.replace("❯ ", "❯ esc to interrupt")), State::Idle);
        assert_eq!(state(&idle.replace("❯ ", "❯ 1. Yes\n  2. No")), State::Idle);
        assert_eq!(state(&format!("❯ 1. Explain this\n{idle}")), State::Idle);
        for fixture in [
            include_str!("../../../../app/Tests/TexoCoreTests/Fixtures/ClaudeSetup/animated-confirm.txt"),
            include_str!("../../../../app/Tests/TexoCoreTests/Fixtures/ClaudeSetup/console.txt"),
            include_str!("../../../../app/Tests/TexoCoreTests/Fixtures/ClaudeSetup/real-multi.txt"),
            include_str!("../../../../app/Tests/TexoCoreTests/Fixtures/ClaudeSetup/real-single.txt"),
            include_str!("../../../../app/Tests/TexoCoreTests/Fixtures/ClaudeSetup/real-review.txt"),
        ] {
            assert_eq!(state(fixture), State::Interaction);
        }
        let busy = idle.replace(
            "⏺ Finished.",
            "✻ Thinking… (2s · ↓ 10 tokens · esc to interrupt)",
        );
        assert_eq!(state(&busy), State::Busy);
        assert_eq!(state("No output for a long time"), State::Unknown);
        assert_eq!(state("⏺ Here are steps:\n1. One\n2. Two\n"), State::Unknown);
        assert_eq!(
            state("Do you want to proceed?\n❯ 1. Yes\n  2. No\nEnter to confirm · Esc to cancel"),
            State::Interaction
        );
        // Old status text above the live footer cannot settle the current turn.
        let mut screen = "esc to interrupt\n".to_owned();
        screen.push_str(&"old conversation line\n".repeat(16));
        screen.push_str(idle);
        assert_eq!(state(&screen), State::Idle);

    }

    #[test]
    fn steering_requires_an_empty_live_busy_composer() {
        let busy = "⏺ Working\n✻ Thinking… (esc to interrupt)\n────────────────────\n❯ \n────────────────────\n? for shortcuts";
        assert!(can_steer(busy));
        assert!(can_steer(&busy.replace("❯ ", "❯\u{a0}Press up to edit queued messages")));
        assert!(!can_steer(&busy.replace("❯ ", "❯ existing draft")));
        assert!(!can_steer(&format!("{busy}\n{}", busy.replace("❯ ", "❯ existing draft"))));
        assert!(!can_steer(&busy.replace("❯ ", "❯ \nwrapped draft")));
        assert!(!can_steer(&busy.replace("✻ Thinking… (esc to interrupt)\n", "")));
        assert!(!can_steer("✻ Thinking… (esc to interrupt)"));
        assert!(!can_steer(&format!("{busy}\nDo you want to proceed?\n❯ 1. Yes\n  2. No\nEnter to confirm · Esc to cancel")));
    }

    #[test]
    fn unnumbered_questionnaire_submit_remains_interactive_until_explicit_answer() {
        let screen = "────────────────────\n← □ 客户端  ✔ Submit →\n────────────────────\n│ 选择哪些？\n  1. [✓] Mac\n  2. [ ] Android\n  3. [ ] Type something\n❯ Submit\n────────────────────\n  4. Chat about this\n\nEnter to select · Tab/Arrow keys to navigate · esc to cancel";
        assert_eq!(state(screen), State::Interaction);
        assert_eq!(
            state(&screen.replace("❯ Submit", "❯ Next")),
            State::Interaction
        );
        assert_eq!(
            state(&screen.replace("❯ Submit", "❯ Chat about this")),
            State::Interaction
        );
        let composer = format!(
            "{screen}\n────────────────────\n❯ Submit\n────────────────────\n? for shortcuts"
        );
        assert_eq!(state(&composer), State::Idle);
    }

    #[test]
    fn browser_setup_and_skill_initializing_have_distinct_states() {
        let browser = include_str!("../../../../app/Tests/TexoCoreTests/Fixtures/ClaudeSetup/browser-setup.txt");
        let initializing = include_str!("../../../../app/Tests/TexoCoreTests/Fixtures/ClaudeSetup/skill-initializing.txt");
        assert_eq!(state(initializing), State::Busy);
        assert_eq!(state(browser), State::Interaction);
        assert_eq!(state(&format!("{initializing}\n{browser}")), State::Interaction);
        assert!(!browser_setup(&browser.replace("Don't ask again", "Unknown action")));
    }

    fn fixture() -> String {
        format!(
            "Welcome to Claude Code\n█████\nChoose the text style that looks best with your terminal\nTo change this later, run /theme\n\n{}\n╌╌╌╌╌\nfunction greet() {{}}",
            THEMES
                .iter()
                .enumerate()
                .map(|(i, (_, label, _))| format!(
                    "{}{}",
                    if i == 1 { "❯ ✔ " } else { "    " },
                    label
                ))
                .collect::<Vec<_>>()
                .join("\n")
        )
    }

    #[test]
    fn native_theme_keeps_all_choices_and_current_selection_without_artwork() {
        let screen = fixture();
        let theme = theme_screen(&screen).unwrap();
        assert_eq!(theme.selected, 1);

    }

    #[test]
    fn changed_partial_or_unselected_menu_falls_back_without_guessing() {
        let screen = fixture();
        for changed in [
            screen.replace("❯ ✔ ", "    "),
            screen.replace("Light mode", "New mode"),
            screen.replace("    Light mode (ANSI colors only)", ""),
            screen.replace("    Light mode\n", "❯   Light mode\n"),
        ] {
            assert!(theme_screen(&changed).is_none());

        }
        let six = screen.replace("    Auto (match terminal)\n", "");
        assert_eq!(theme_screen(&six).unwrap().selected, 0);

    }
}
