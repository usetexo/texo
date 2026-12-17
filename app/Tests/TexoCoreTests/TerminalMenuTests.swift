import Foundation
import Testing
@testable import TexoCore

struct TerminalMenuTests {
    @Test func confirmationStatusRedrawDoesNotChangeQuestionOrNavigation() throws {
        let raw = try fixture("animated-confirm")
        let menu = try #require(TerminalMenu.parse(raw))
        #expect(menu.title == "Claude Code confirmation")
        #expect(!menu.prompt.contains("Churned"))
        #expect(menu.prompt.contains("Send the comment?"))
        for glyph in ["✢", "✳", "✶", "✻", "✽", "✴"] {
            let redrawn = raw.replacingOccurrences(of: "✻", with: glyph)
                .replacingOccurrences(of: "1m 44s", with: "2m 1s")
            #expect(TerminalMenu.parse(redrawn) == menu)
            var navigation = TerminalMenuNavigation(menu: menu, target: 1)
            #expect(navigation.next(menu: menu, requestID: "first") == .key("下一项（↓）", finished: false))
            let moved = redrawn.replacingOccurrences(of: "❯ 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "❯ 2.")
            #expect(navigation.next(menu: TerminalMenu.parse(moved), requestID: "second") == .key("继续（Enter）", finished: true))
        }
        for changed in [raw.replacingOccurrences(of: "comment?", with: "release?"),
                        raw.replacingOccurrences(of: "2. No", with: "2. Later"),
                        raw + "\nA new warning"] {
            #expect(TerminalMenu.parse(changed)?.identity != menu.identity)
        }
        let prose = raw.replacingOccurrences(of: "✻ Churned for 1m 44s · done 2:25 PM", with: "✻ Important: wait for the customer's answer…")
        #expect(TerminalMenu.parse(prose)?.prompt.contains("customer's answer") == true)
    }
    @Test func autoModeSetupShowsCurrentValuesAndOnlySendsRequestedActions() throws {
        let raw = try fixture("auto-mode-setup")
        let menu = try #require(TerminalMenu.parse(raw))
        #expect(menu.autoModeSetup)
        #expect(menu.options.map(\.description) == ["Mixed", "false", "false", ""])
        #expect(menu.selected == 1)
        #expect(menu.prompt.contains("shell history and other repositories"))
        var toggle = TerminalMenuNavigation(menu: menu, target: 2, text: "向右（→）")
        #expect(toggle.next(menu: menu, requestID: "one") == .key("下一项（↓）", finished: false))
        #expect(toggle.next(menu: menu, requestID: "one") == .wait)
        let moved = raw.replacingOccurrences(of: "❯ Also scan shell history", with: "  Also scan shell history")
            .replacingOccurrences(of: "  Also scan your other repos", with: "❯ Also scan your other repos")
        #expect(toggle.next(menu: TerminalMenu.parse(moved), requestID: "two") == .key("向右（→）", finished: true))
        var stale = TerminalMenuNavigation(menu: menu, target: 2, text: "向右（→）")
        _ = stale.next(menu: menu, requestID: "one")
        #expect(stale.next(menu: TerminalMenu.parse(moved.replacingOccurrences(of: "history    false", with: "history    true")), requestID: "two") == .changed)
        var proceed = TerminalMenuNavigation(menu: menu, target: 3)
        #expect(proceed.next(menu: menu, requestID: "one") == .key("下一项（↓）", finished: false))
        #expect(proceed.next(menu: TerminalMenu.parse(moved), requestID: "two") == .key("下一项（↓）", finished: false))
        let ready = moved.replacingOccurrences(of: "❯ Also scan your other repos", with: "  Also scan your other repos").replacingOccurrences(of: "  Continue", with: "❯ Continue")
        #expect(proceed.next(menu: TerminalMenu.parse(ready), requestID: "three") == .key("继续（Enter）", finished: true))
        for invalid in [raw.replacingOccurrences(of: "false", with: "unknown"), raw.replacingOccurrences(of: "❯", with: " "), raw.replacingOccurrences(of: "  Continue", with: "  Delete"), raw + "\n❯ new prompt"] {
            #expect(TerminalMenu.parse(invalid) == nil)
        }
    }
    @Test func capturedClaudeQuestionPagesRemainStructured() throws {
        let multi = try #require(TerminalMenu.parse(fixture("real-multi")))
        let next = try #require(TerminalMenu.parse(fixture("real-multi-next")))
        let typed = try #require(TerminalMenu.parse(fixture("real-multi-text")))
        #expect(multi.questionnaire?.submitIndex == 3)
        #expect(next.selected == 3)
        #expect(typed.questionnaire?.inputText == "补充结果")
        #expect(typed.options[2].checked == true)
        #expect(multi.identity == next.identity && next.identity == typed.identity)
        let single = try #require(TerminalMenu.parse(fixture("real-single")))
        let answered = try #require(TerminalMenu.parse(fixture("real-single-answered")))
        let custom = try #require(TerminalMenu.parse(fixture("real-single-text")))
        #expect(answered.questionnaire?.chosenIndex == 0)
        #expect(answered.options[0].label == "保留结果")
        #expect(custom.questionnaire?.chosenIndex == 2)
        #expect(custom.questionnaire?.inputIndex == 2)
        #expect(custom.questionnaire?.inputText == "自定义回复")
        #expect(single.identity == answered.identity && single.identity == custom.identity)
        #expect(TerminalMenu.parse(try fixture("real-review"))?.questionnaireReview == true)
    }
    private var multiPage: String {
        """
        Old conversation and numbered output: 1. ignore this
        ────────────────────────────────────────
        ← □ 客户端  □ 处理  ✔ Submit →
        ────────────────────────────────────────
        │ 选择需要检查的客户端？

        ❯ 1. [ ] Mac
             检查桌面问卷
          2. [ ] Android
             检查手机问卷
          3. [ ] Type something
             Next
        ────────────────────────────────────────
          4. Chat about this

        Enter to select · Tab/Arrow keys to navigate · esc to cancel
        """
    }

    @Test func realMultiselectHasAnUnnumberedSubmitFocusBeforeChat() throws {
        let raw = multiPage
        let menu = try #require(TerminalMenu.parse(raw))
        #expect(menu.questionnaire?.multiSelect == true)
        #expect(menu.questionnaire?.submitIndex == 3)
        #expect(menu.questionnaire?.chatIndex == 4)
        #expect(menu.options.count == 5)
        var navigation = TerminalMenuNavigation(menu: menu, selected: [0])
        #expect(navigation.next(menu: menu, requestID: "one") == .key("切换选择（Space）", finished: false))
        let checked = raw.replacingOccurrences(of: "1. [ ]", with: "1. [✓]")
        #expect(navigation.next(menu: TerminalMenu.parse(checked), requestID: "two") == .key("下一项（↓）", finished: false))
        let second = focus(checked, "2.")
        #expect(navigation.next(menu: TerminalMenu.parse(second), requestID: "three") == .key("下一项（↓）", finished: false))
        let input = focus(checked, "3.")
        #expect(navigation.next(menu: TerminalMenu.parse(input), requestID: "four") == .key("下一项（↓）", finished: false))
        let submit = focus(checked, "Next")
        #expect(TerminalMenu.parse(submit)?.selected == 3)
        #expect(navigation.next(menu: TerminalMenu.parse(submit), requestID: "five") == .key("继续（Enter）", finished: true))
        var stale = TerminalMenuNavigation(menu: menu, selected: [0])
        _ = stale.next(menu: menu, requestID: "one")
        #expect(stale.next(menu: menu, requestID: "two") == .changed)
        #expect(TerminalMenu.parse(raw.replacingOccurrences(of: "Next", with: "Submit"))?.questionnaire?.submitIndex == 3)
        #expect(TerminalMenu.parse(raw.replacingOccurrences(of: "  4. Chat about this\n", with: ""))?.questionnaire?.submitIndex == 3)
    }

    @Test func multiselectTextWaitsForPasteThenUsesSubmitInsteadOfTogglingOther() throws {
        let raw = focus(multiPage, "3.")
        let menu = try #require(TerminalMenu.parse(raw))
        var navigation = TerminalMenuNavigation(menu: menu, target: 2, text: "保留完整结果", selected: [0])
        #expect(navigation.next(menu: menu, requestID: "one") == .key("上一项（↑）", finished: false))
        #expect(navigation.next(menu: TerminalMenu.parse(focus(raw, "2.")), requestID: "two") == .key("上一项（↑）", finished: false))
        let first = focus(raw, "1.")
        #expect(navigation.next(menu: TerminalMenu.parse(first), requestID: "three") == .key("切换选择（Space）", finished: false))
        let checked = first.replacingOccurrences(of: "1. [ ]", with: "1. [✓]")
        #expect(navigation.next(menu: TerminalMenu.parse(checked), requestID: "four") == .key("下一项（↓）", finished: false))
        #expect(navigation.next(menu: TerminalMenu.parse(focus(checked, "2.")), requestID: "five") == .key("下一项（↓）", finished: false))
        let other = focus(checked, "3.")
        #expect(navigation.next(menu: TerminalMenu.parse(other), requestID: "six") == .paste("保留完整结果"))
        let typed = other.replacingOccurrences(of: "3. [ ] Type something", with: "3. [✓] 保留完整结果")
        #expect(TerminalMenu.parse(typed)?.identity == menu.identity)
        #expect(navigation.next(menu: TerminalMenu.parse(typed), requestID: "seven") == .key("下一项（↓）", finished: false))
        #expect(navigation.next(menu: TerminalMenu.parse(focus(typed, "Next")), requestID: "eight") == .key("继续（Enter）", finished: true))
        var stale = TerminalMenuNavigation(menu: menu, target: 2, text: "补充", selected: [])
        #expect(stale.next(menu: menu, requestID: "one") == .paste("补充"))
        #expect(stale.next(menu: menu, requestID: "two") == .changed)
    }

    @Test func reviewShowsAllAnswersAndRequiresExplicitSubmission() throws {
        let raw = """
        Old conversation
        ────────────────────────────────────────
        ← ☒ 客户端  ☒ 处理  ✔ Submit →
        Review your answers

         选择需要检查的客户端？
           → Mac, Android
         验证之后怎么处理？
           → 保留结果

        Ready to submit your answers?

        ❯ 1. Submit answers
          2. Cancel
        """
        let menu = try #require(TerminalMenu.parse(raw))
        #expect(menu.questionnaireReview)
        #expect(menu.prompt.contains("Mac, Android"))
        #expect(menu.prompt.contains("保留结果"))
        #expect(!menu.prompt.contains("Old conversation"))
        #expect(menu.options.map(\.label) == ["Submit answers", "Cancel"])
        var cancel = TerminalMenuNavigation(menu: menu, target: 1)
        #expect(cancel.next(menu: menu, requestID: "one") == .key("下一项（↓）", finished: false))
        #expect(cancel.next(menu: TerminalMenu.parse(focus(raw, "2.")), requestID: "two") == .key("继续（Enter）", finished: true))
        #expect(TerminalMenu.parse(raw.replacingOccurrences(of: "❯", with: " ")) == nil)
        #expect(TerminalMenu.parse(raw + "\n❯ another prompt") == nil)
        #expect(TerminalMenu.parse(raw.replacingOccurrences(of: "2. Cancel", with: "2. Delete")) == nil)
    }

    private func focus(_ raw: String, _ row: String) -> String {
        raw.replacingOccurrences(of: "❯ ", with: "  ")
            .components(separatedBy: .newlines).map { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return trimmed.hasPrefix(row) ? "❯ " + trimmed : line
            }.joined(separator: "\n")
    }
    @Test func singleQuestionWithoutSubmitTabStillUsesNativeChoices() throws {
        let raw = try fixture("questionnaire")
            .replacingOccurrences(of: "← ☒ Web 形式  □ 发布  ✔ Submit →\n", with: "")
            .replacingOccurrences(of: "Tab/Arrow keys to navigate", with: "↑/↓ to navigate")
        let menu = try #require(TerminalMenu.parse(raw))
        #expect(menu.questionnaire?.tabs.isEmpty == true)
        #expect(menu.prompt.hasPrefix("做好之后"))
        #expect(menu.options.count == 4)
        #expect(!menu.prompt.contains("Old conversation"))
    }
    @Test func questionnaireKeepsQuestionDescriptionsFreeTextAndChat() throws {
        let raw = try fixture("questionnaire")
        let menu = try #require(TerminalMenu.parse(raw))
        #expect(menu.title == "Claude has a question")
        #expect(menu.prompt.hasPrefix("做好之后直接公网发布吗？"))
        #expect(!menu.prompt.contains("Old conversation"))
        #expect(menu.options.count == 4)
        #expect(menu.options[0].label == "做完直接发布")
        #expect(menu.options[0].description.hasSuffix("公网验收，写 CHANGELOG。"))
        #expect(menu.options[1].description.contains("我确认后再发布"))
        #expect(menu.selected == 2)
        #expect(menu.questionnaire?.inputIndex == 2)
        #expect(menu.questionnaire?.chatIndex == 3)
        #expect(menu.questionnaire?.multiSelect == false)
        #expect(menu.questionnaire?.tabs == ["✓ Web 形式", "发布", "Submit"])
        // The bottom Chat row must stay part of the same navigation range.
        var chat = TerminalMenuNavigation(menu: menu, target: 3)
        #expect(chat.next(menu: menu, requestID: "one") == .key("下一项（↓）", finished: false))
        let chatting = try #require(TerminalMenu.parse(raw.replacingOccurrences(of: "❯ 3.", with: "  3.").replacingOccurrences(of: "  4.", with: "❯ 4.")))
        #expect(chat.next(menu: chatting, requestID: "two") == .key("继续（Enter）", finished: true))
    }

    @Test func questionnaireNavigationDoesNotAnswerChangedOrPartialPages() throws {
        let raw = try fixture("questionnaire")
        let menu = try #require(TerminalMenu.parse(raw))
        #expect(TerminalMenu.parse(raw.replacingOccurrences(of: "  4. Chat about this", with: "")) == nil)
        #expect(TerminalMenu.parse(raw.replacingOccurrences(of: "  2.", with: "  8.")) == nil)
        #expect(TerminalMenu.parse(raw.replacingOccurrences(of: "❯", with: " ")) == nil)
        for changed in [raw.replacingOccurrences(of: "公开桶", with: "另一个桶"), raw.replacingOccurrences(of: "□ 发布", with: "□ 发布限制")] {
            var navigation = TerminalMenuNavigation(menu: menu, target: 0)
            _ = navigation.next(menu: menu, requestID: "one")
            #expect(navigation.next(menu: TerminalMenu.parse(changed), requestID: "two") == .changed)
        }
    }

    @Test func freeTextWaitsForInputFocusAndPreservesTheAnswer() throws {
        let raw = try fixture("questionnaire")
        let first = raw.replacingOccurrences(of: "❯ 3.", with: "  3.").replacingOccurrences(of: "  2.", with: "❯ 2.")
        let menu = try #require(TerminalMenu.parse(first))
        var navigation = TerminalMenuNavigation(menu: menu, target: 2, text: "先给我看\n不要发布")
        #expect(navigation.next(menu: menu, requestID: "one") == .key("下一项（↓）", finished: false))
        let withoutEditorHint = raw.replacingOccurrences(of: " · ctrl+g to edit in vim", with: "")
        #expect(navigation.next(menu: TerminalMenu.parse(withoutEditorHint), requestID: "two") == .key("先给我看\n不要发布", finished: true))
        var replacement = TerminalMenuNavigation(menu: menu, target: 2, text: "新答案", canPaste: true)
        #expect(replacement.next(menu: menu, requestID: "one") == .key("下一项（↓）", finished: false))
        #expect(replacement.next(menu: TerminalMenu.parse(withoutEditorHint), requestID: "two") == .replaceAndSubmit("新答案"))
    }

    @Test func checkboxSelectionAcknowledgesEveryMoveAndToggle() throws {
        let raw = try fixture("questionnaire")
            .replacingOccurrences(of: "  1. 做完直接发布", with: "❯ 1. [x] 做完直接发布")
            .replacingOccurrences(of: "  2. 做完先给我看", with: "  2. [ ] 做完先给我看")
            .replacingOccurrences(of: "❯ 3.", with: "  3.")
            .replacingOccurrences(of: "Enter to select", with: "Space to toggle · Enter to select")
        let menu = try #require(TerminalMenu.parse(raw))
        #expect(menu.questionnaire?.multiSelect == true)
        var navigation = TerminalMenuNavigation(menu: menu, selected: [1])
        #expect(navigation.next(menu: menu, requestID: "one") == .key("切换选择（Space）", finished: false))
        #expect(navigation.next(menu: menu, requestID: "one") == .wait)
        let untoggled = raw.replacingOccurrences(of: "[x]", with: "[ ]").replacingOccurrences(of: "□ 发布", with: "☒ 发布")
        #expect(navigation.next(menu: TerminalMenu.parse(untoggled), requestID: "two") == .key("下一项（↓）", finished: false))
        let moved = untoggled.replacingOccurrences(of: "❯ 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "❯ 2.")
        #expect(navigation.next(menu: TerminalMenu.parse(moved), requestID: "three") == .key("切换选择（Space）", finished: false))
        let toggled = moved.replacingOccurrences(of: "2. [ ]", with: "2. [x]")
        #expect(navigation.next(menu: TerminalMenu.parse(toggled), requestID: "four") == .key("继续（Enter）", finished: true))
        var stale = TerminalMenuNavigation(menu: menu, selected: [1])
        _ = stale.next(menu: menu, requestID: "one")
        #expect(stale.next(menu: menu, requestID: "two") == .changed)
        // Custom text is sent only after locally edited checkboxes have reached
        // the requested values; it must not drop the other selected answers.
        var withText = TerminalMenuNavigation(menu: menu, target: 2, text: "补充", selected: [0])
        #expect(withText.next(menu: menu, requestID: "one") == .key("下一项（↓）", finished: false))
        let second = raw.replacingOccurrences(of: "❯ 1.", with: "  1.").replacingOccurrences(of: "  2.", with: "❯ 2.")
        #expect(withText.next(menu: TerminalMenu.parse(second), requestID: "two") == .key("下一项（↓）", finished: false))
        let other = raw.replacingOccurrences(of: "❯ 1.", with: "  1.").replacingOccurrences(of: "  3.", with: "❯ 3.")
        #expect(withText.next(menu: TerminalMenu.parse(other), requestID: "three") == .key("补充", finished: true))
    }

    @Test func multiSelectQuestionsKeepTerminalControls() {
        let menu = "选择哪些？\n❯ 1. A\n  2. B\nEnter to confirm"
        #expect(TerminalMenu.parse(menu) != nil)
        #expect(TerminalMenu.parse(menu + " · Space to select") == nil)
        #expect(TerminalMenu.parse(menu + " · Space to toggle") == nil)
        #expect(TerminalMenu.parse(menu.replacingOccurrences(of: "1. A", with: "1. ☑ A")) == nil)
    }
    private func fixture(_ name: String) throws -> String {
        let path = TestSources.directory
            .appendingPathComponent("Fixtures/ClaudeSetup/\(name).txt")
        return try String(contentsOf: path, encoding: .utf8)
    }

    private func selecting(_ screen: String, _ number: Int) -> String {
        screen.replacingOccurrences(of: "❯ ", with: "  ")
            .replacingOccurrences(of: "   \(number).", with: " ❯ \(number).")
    }

    @Test func realLoginScreensBecomeNativeChoices() throws {
        let login = try #require(TerminalMenu.parse(fixture("login")))
        #expect(login.title == "Sign in to Claude Code")
        #expect(login.prompt == "Choose a sign-in method")
        #expect(login.selected == 0)
        #expect(login.options.map(\.label) == ["Claude subscription account", "Anthropic Console account", "Third-party platform"])
        #expect(login.options[1].description == "API usage billing")
        #expect(login.options[2].description.contains("Microsoft Foundry"))
        let console = try #require(TerminalMenu.parse(fixture("console")))
        #expect(console.options[1].description.contains("Adds a key"))
        #expect(console.options.last?.label == "Back")
        let providers = try #require(TerminalMenu.parse(fixture("providers")))
        #expect(providers.options.count == 4)
        #expect(providers.footer.contains("https://code.claude.com/docs/en/microsoft-foundry"))
    }

    @Test func unnumberedTrustFolderKeepsWarningAndRequiresExplicitChoice() throws {
        let raw = """
        Claude Code'll be able to read, edit, and execute files here.
        ⚠ This folder pre-approves 94 tool permissions in .claude/settings.json.
        These will apply without asking. Only proceed if you trust this configuration.
        Security guide

        › No, exit
          Yes, I trust this folder

        Enter to confirm · Esc to cancel
        """
        let menu = try #require(TerminalMenu.parse(raw))
        #expect(menu.title == "Trust this folder?")
        #expect(menu.prompt.contains("pre-approves 94 tool permissions"))
        #expect(menu.options.map(\.label) == ["No, exit", "Yes, I trust this folder"])
        #expect(menu.selected == 0)
        var navigation = TerminalMenuNavigation(menu: menu, target: 1)
        #expect(navigation.next(menu: menu, requestID: "one") == .key("下一项（↓）", finished: false))
        let trusted = raw.replacingOccurrences(of: "› No, exit", with: "  No, exit")
            .replacingOccurrences(of: "  Yes, I trust this folder", with: "› Yes, I trust this folder")
        #expect(navigation.next(menu: TerminalMenu.parse(trusted), requestID: "two") == .key("继续（Enter）", finished: true))
        #expect(TerminalMenu.parse(raw.replacingOccurrences(of: "›", with: " ")) == nil)
        #expect(TerminalMenu.parse(raw.replacingOccurrences(of: "Yes, I trust this folder", with: "Yes, continue")) == nil)
    }

    @Test func genericMenusKeepContextWarningsAndWrappedDescriptions() throws {
        let raw = "Accessing workspace: /tmp/project\nOnly continue if you trust this folder.\n\n ❯ 1. Yes, I trust this folder\n   2. No, exit\n\nEnter to confirm"
        let menu = try #require(TerminalMenu.parse(raw))
        #expect(menu.prompt.contains("/tmp/project"))
        #expect(menu.prompt.contains("Only continue if you trust"))
        #expect(menu.options[1].label == "No, exit")
        #expect(menu.footer == "Enter to confirm")
        let wrapped = try fixture("login").replacingOccurrences(of: "Microsoft Foundry, Google Vertex AI", with: "Microsoft Foundry,\n      Google Vertex AI")
        #expect(TerminalMenu.parse(wrapped)?.options[2].description.contains("Google Vertex AI") == true)
        let warning = try fixture("login").replacingOccurrences(of: "Select login method:", with: "Managed settings restrict your sign-in options.\n Select login method:")
        #expect(TerminalMenu.parse(warning)?.prompt.contains("Managed settings restrict") == true)
        let billing = try fixture("login").replacingOccurrences(of: "API usage billing", with: "API usage billing; extra warning")
        #expect(TerminalMenu.parse(billing)?.options[1].description.contains("extra warning") == true)
    }

    @Test func incompleteOrAmbiguousScreensRemainTerminalText() throws {
        let raw = try fixture("login")
        #expect(TerminalMenu.parse(raw.replacingOccurrences(of: "❯", with: " ")) == nil)
        #expect(TerminalMenu.parse(raw.replacingOccurrences(of: "   2.", with: " ❯ 2.")) == nil)
        #expect(TerminalMenu.parse(raw.replacingOccurrences(of: "   2.", with: "   4.")) == nil)
        #expect(TerminalMenu.parse("1. list item\n2. another item") == nil)
    }

    @Test func navigationWaitsForEveryAcknowledgedArrowBeforeEnter() throws {
        let raw = try fixture("login")
        let menu = try #require(TerminalMenu.parse(raw))
        var navigation = TerminalMenuNavigation(menu: menu, target: 2)
        #expect(navigation.next(menu: menu, requestID: "one") == .key("下一项（↓）", finished: false))
        #expect(navigation.next(menu: menu, requestID: "one") == .wait)
        let second = try #require(TerminalMenu.parse(selecting(raw, 2)))
        #expect(navigation.next(menu: second, requestID: "two") == .key("下一项（↓）", finished: false))
        let third = try #require(TerminalMenu.parse(selecting(raw, 3)))
        #expect(navigation.next(menu: third, requestID: "three") == .key("继续（Enter）", finished: true))
        var back = TerminalMenuNavigation(menu: third, target: 0)
        #expect(back.next(menu: third, requestID: "three") == .key("上一项（↑）", finished: false))
    }

    @Test func changedPageMissingAcknowledgementAndReorderedOptionsNeverConfirm() throws {
        let raw = try fixture("login")
        let menu = try #require(TerminalMenu.parse(raw))
        for next in [menu, TerminalMenu.parse(try fixture("console")), TerminalMenu.parse(raw + "\nNew warning"), nil] {
            var navigation = TerminalMenuNavigation(menu: menu, target: 1)
            _ = navigation.next(menu: menu, requestID: "one")
            #expect(navigation.next(menu: next, requestID: "two") == .changed)
        }
        var navigation = TerminalMenuNavigation(menu: menu, target: 1)
        _ = navigation.next(menu: menu, requestID: "one")
        // Some older bridges reuse an ID when an external action changes pages.
        #expect(navigation.next(menu: TerminalMenu.parse(try fixture("console")), requestID: "one") == .changed)
    }
}
