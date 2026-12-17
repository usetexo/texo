import AppKit
import Testing
import TexoCore
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct OmnibarCreationTests {
    @Test func preservesMenuIconsAndSelectionColors() throws {
        let row = OmnibarCreationRow(frame: NSRect(x: 0, y: 0, width: 500, height: 36))
        let buttons = row.subviews.compactMap { $0 as? NativeCustomButton }
        let main = try #require(buttons.first)
        let terminal = try #require(buttons.last)
        for choice in [Omnibar.Creation.program(.shell), .web, .openFolder, .openTextFile] {
            let original = try #require(choice.icon.image)
            for compact in [true, false] {
                row.configure(choice: choice, compact: compact, selected: false, emphasizeTUI: false,
                              enabled: true, help: "", tuiHelp: nil) { _ in }
                #expect(main.iconImage === original)
                #expect(main.iconTint == nil)
            }
        }
        row.configure(choice: .program(.claudePanel), compact: false, selected: true, emphasizeTUI: true,
                      enabled: true, help: "", tuiHelp: "") { _ in }
        #expect(terminal.normalFill == NativePanePalette.surfaceHover)
        #expect(terminal.hoverFill == NativePanePalette.surfaceHover)
        #expect(terminal.titleColor == NativePanePalette.text)
        #expect(terminal.hoverTitleColor == NativePanePalette.text)
    }

    @Test func independentClicksAndReuse() throws {
        let row = OmnibarCreationRow(frame: NSRect(x: 0, y: 0, width: 500, height: 36))
        var actions: [Omnibar.Creation] = []
        func display(_ choice: Omnibar.Creation, enabled: Bool = true) {
            row.configure(choice: choice, compact: false, selected: true, emphasizeTUI: false,
                          enabled: enabled, help: "", tuiHelp: "") { actions.append($0) }
            row.layoutSubtreeIfNeeded()
        }
        display(.program(.claudePanel))
        let buttons = row.subviews.compactMap { $0 as? NativeCustomButton }
        let main = try #require(buttons.first)
        let terminal = try #require(buttons.last)
        #expect(main !== terminal)
        #expect(main.titleFont.pointSize == MacType.list)
        #expect(terminal.titleFont.pointSize == MacType.secondary)
        #expect(terminal.normalFill.alphaComponent == 0)
        #expect(terminal.borderWidth == 0)
        #expect(terminal.accessibilityCustomLabel == "Claude TUI")
        #expect(main.frame.maxX <= terminal.frame.minX)
        #expect(terminal.frame.height == MacControl.regular)
        main.performClick(nil)
        terminal.performClick(nil)
        #expect(actions == [.program(.claudePanel), .program(.claudeInteractive)])
        display(.program(.codexPanel), enabled: false)
        terminal.performClick(nil)
        main.performClick(nil)
        #expect(actions.count == 2)
        display(.program(.codexPanel))
        #expect(terminal.accessibilityPerformPress())
        #expect(actions.last == .program(.codex))
        display(.program(.codex))
        #expect(terminal.isHidden)
        main.performClick(nil)
        #expect(actions.last == .program(.codex))
        #expect(actions.count == 4)
    }

    @Test func claudeTUILaunchesDirectlyOnTargetMachine() throws {
        let panel = WorkspaceModel.NewSessionProgram.claudePanel
        let tui = try #require(panel.tuiPartner)
        let remote = Remote(name: "box", host: "box.invalid", texoBin: "/srv/bin/texo", socket: "/tmp/box")
        #expect(tui.command() == ["claude"])
        #expect(tui.command(on: remote) == ["claude"])
        #expect(tui.command(prompt: "hello world", on: remote) == ["claude", "hello world"])
        #expect(!tui.streamsEvents && tui.needsLoginShell && !tui.hostedInTmux)
        #expect(panel.command(on: remote) == ["/srv/bin/texo", "claude-app"])
        #expect(panel.streamsEvents)
    }

    @Test func agentOrderMergesSavedOrderWithDefaults() {
        typealias Program = WorkspaceModel.NewSessionProgram
        #expect(Program.agentOrder([]) == Program.defaultAgentOrder)
        #expect(Program.defaultAgentOrder.first == .claudePanel)
        let merged = Program.agentOrder(["ctxAgent", "futureAgent", "codex", "ctxAgent", "kimi"])
        #expect(merged.prefix(2) == [.ctxAgent, .kimi])
        #expect(Set(merged) == Set(Program.defaultAgentOrder) && merged.count == Program.defaultAgentOrder.count)
        let groups = Program.menuGroups(order: ["minimax"])
        #expect(groups[0].first == .minimax && groups[1].first == .minimaxTui)
        #expect(groups[1] == groups[0].compactMap(\.tuiPartner))
    }

    @Test func missingToolsSinkAndRememberedProgramFollowsMachine() {
        var context = Omnibar.Context()
        context.machines.append(Omnibar.Machine(remote: "box", label: "box", home: "/root", directory: "/root"))
        context.toolInstalled = { tool, remote in remote == nil && tool == "claude" ? false : nil }
        context.rememberedProgram = { remote in remote == "box" ? .codex : nil }
        let bar = Omnibar(context: context, folder: nil, creation: .program(.codexPanel))
        let agents = bar.creationGroups[0].choices
        #expect(agents.last == .program(.claudePanel) && agents.first == .program(.codexPanel))
        #expect(bar.isMissing(.program(.claudePanel)) && !bar.isMissing(.program(.codexPanel)))
        bar.selectMachine("box")
        #expect(bar.creationGroups[0].choices.first == .program(.claudePanel))
        #expect(bar.creation == .program(.codex))
        #expect(bar.selectedRow == .create(.program(.codexPanel)) && bar.prefersTUI)
    }
}
