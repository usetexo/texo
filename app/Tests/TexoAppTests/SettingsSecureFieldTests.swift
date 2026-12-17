import AppKit
import Foundation
import Testing
import TexoCore
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct SettingsSecureFieldTests {
    private static func makeWindow(width: CGFloat = 720, height: CGFloat = 560) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: -12_000, y: -12_000, width: width, height: height),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    private static func withIsolatedTexoHome(_ body: () async throws -> Void) async throws {
        try #require(WorkspacePersistence.waitForPendingIO(timeout: 10))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("texo-settings-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let previous = getenv("TEXO_HOME").map { String(cString: $0) }
        try #require(setenv("TEXO_HOME", root.path, 1) == 0)
        defer {
            #expect(WorkspacePersistence.waitForPendingIO(timeout: 10))
            if let previous {
                setenv("TEXO_HOME", previous, 1)
            } else {
                unsetenv("TEXO_HOME")
            }
            try? FileManager.default.removeItem(at: root)
        }
        try await body()
    }

    @Test func secureFieldFocusEditAndSubmit() throws {
        let (box, field) = SettingsKit.secureField("", placeholder: "Master Password", width: 260, id: "test.secure")
        let window = Self.makeWindow(width: 360, height: 120)
        defer { window.orderOut(nil) }
        window.contentView = box
        box.layoutSubtreeIfNeeded()

        let found = try #require(box.descendants(NSTextField.self).first { $0.identifier?.rawValue == "test.secure" })
        #expect(found is NSSecureTextField)
        #expect(found.cell is NSSecureTextFieldCell)

        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(nil)

        var changes: [String] = []
        var commits: [String] = []
        var submits = 0
        field.onChange = { changes.append($0) }
        field.onCommit = { commits.append($0) }
        field.onSubmit = { submits += 1 }

        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor())
        editor.insertText("secret")
        #expect(changes == ["secret"])
        #expect(field.stringValue == "secret")

        editor.insertNewline(nil)
        #expect(commits == ["secret"])
        #expect(submits == 1)
    }

    @Test func syncSignInButtonsEnableOnEmailAndPasswordWithoutRebuilding() async throws {
        try await Self.withIsolatedTexoHome {
            let model = WorkspaceModel()
            defer { model.stop() }
            model.settings.syncServer = "https://sync.example.test"

            let part = SyncSettingsPart(model: model, expanded: true, comingSoon: false)
            let window = Self.makeWindow(width: 720, height: 560)
            defer { window.orderOut(nil) }
            window.contentView = part.view
            part.view.layoutSubtreeIfNeeded()
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(nil)

            let emailField = try #require(
                part.view.descendants(NSTextField.self).first { $0.identifier?.rawValue == "sync.email" }
            )
            let passwordField = try #require(
                part.view.descendants(NSTextField.self).first { $0.identifier?.rawValue == "sync.password" }
            )
            #expect(passwordField is NSSecureTextField)

            let buttons = part.view.descendants(NativeCustomButton.self)
            let login = try #require(buttons.first { $0.titleText == L10n.tr("Sign In") })
            let register = try #require(buttons.first { $0.titleText == L10n.tr("Create Account") })
            let cancel = try #require(buttons.first { $0.titleText == L10n.tr("Cancel") })

            #expect(!login.isEnabled)
            #expect(!register.isEnabled)
            #expect(cancel.isEnabled)

            #expect(window.makeFirstResponder(emailField))
            try #require(emailField.currentEditor()).insertText("user@example.com")
            #expect(!login.isEnabled)
            #expect(!register.isEnabled)
            #expect(part.view.descendants(NSTextField.self).first { $0.identifier?.rawValue == "sync.email" } === emailField)
            #expect(part.view.descendants(NSTextField.self).first { $0.identifier?.rawValue == "sync.password" } === passwordField)

            #expect(window.makeFirstResponder(passwordField))
            try #require(passwordField.currentEditor()).insertText("master-secret")
            #expect(login.isEnabled)
            #expect(register.isEnabled)
            #expect(login.alphaValue == 1.0)
            #expect(part.view.descendants(NSTextField.self).first { $0.identifier?.rawValue == "sync.email" } === emailField)
            #expect(part.view.descendants(NSTextField.self).first { $0.identifier?.rawValue == "sync.password" } === passwordField)

            #expect(window.makeFirstResponder(emailField))
            let emailEditor = try #require(emailField.currentEditor())
            emailEditor.selectAll(nil)
            emailEditor.insertText("   ")
            #expect(!login.isEnabled)
            #expect(!register.isEnabled)

            emailEditor.selectAll(nil)
            emailEditor.insertText("user@example.com")
            #expect(login.isEnabled)
            #expect(register.isEnabled)

            #expect(window.makeFirstResponder(passwordField))
            let passwordEditor = try #require(passwordField.currentEditor())
            passwordEditor.selectAll(nil)
            passwordEditor.delete(nil)
            #expect(!login.isEnabled)
            #expect(!register.isEnabled)
        }
    }

    @Test func rebuildingPartPreservesFocusOnSecureField() throws {
        var value = ""
        let part = SettingsRebuildingPart(signature: { value }) {
            let (box, field) = SettingsKit.secureField(value, placeholder: "API key", width: 260, ascii: true, id: "ctx.apiKey")
            field.onChange = { value = $0 }
            return box
        }

        let window = Self.makeWindow(width: 360, height: 120)
        defer { window.orderOut(nil) }
        window.contentView = part.view
        part.view.layoutSubtreeIfNeeded()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(nil)

        let originalField = try #require(
            part.view.descendants(NSTextField.self).first { $0.identifier?.rawValue == "ctx.apiKey" }
        )
        #expect(originalField is NSSecureTextField)
        #expect(window.makeFirstResponder(originalField))
        try #require(originalField.currentEditor()).insertText("sk-1")
        #expect(value == "sk-1")

        part.refresh(force: true)

        let rebuiltField = try #require(
            part.view.descendants(NSTextField.self).first { $0.identifier?.rawValue == "ctx.apiKey" }
        )
        #expect(rebuiltField !== originalField)
        #expect(rebuiltField.stringValue == "sk-1")
        let editor = try #require(rebuiltField.currentEditor())
        #expect(window.firstResponder === editor)
        #expect(editor.selectedRange == NSRange(location: "sk-1".utf16.count, length: 0))
    }

    private static func click(_ view: NSView, in window: NSWindow) -> (hit: NSView?, point: NSPoint) {
        let mid = NSPoint(x: view.bounds.midX, y: view.bounds.midY)
        let inWindow = view.convert(mid, to: nil)
        let hit = window.contentView?.hitTest(inWindow)
        let down = NSEvent.mouseEvent(
            with: .leftMouseDown, location: inWindow, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        )!
        let up = NSEvent.mouseEvent(
            with: .leftMouseUp, location: inWindow, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 0.01, windowNumber: window.windowNumber,
            context: nil, eventNumber: 2, clickCount: 1, pressure: 0
        )!
        window.sendEvent(down)
        window.sendEvent(up)
        return (hit, inWindow)
    }

    @Test func syncSignInEnablesOnAutoFillStringValueAndCommitsEditedServerWithProgressFeedback() async throws {
        try await Self.withIsolatedTexoHome {
            let model = WorkspaceModel()
            defer { model.stop() }
            model.settings.syncServer = "https://old.example.test"

            // The external settings router intentionally redirects .sync to General.
            // Exercise the real sign-in component independently of sidebar visibility.
            let part = SyncSettingsPart(model: model, comingSoon: false)
            defer { withExtendedLifetime(part) {} }
            let hosting = part.view
            let window = Self.makeWindow(width: 740, height: 640)
            defer { window.orderOut(nil) }
            window.contentView = hosting
            window.makeKeyAndOrderFront(nil)
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))

            let openBtn = try #require(
                hosting.descendants(NativeCustomButton.self).first { $0.titleText == L10n.tr("Sign In or Sign Up…") }
            )
            let openClick = Self.click(openBtn, in: window)
            #expect(openClick.hit === openBtn)
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))

            let serverField = try #require(
                hosting.descendants(NSTextField.self).first { $0.identifier?.rawValue == "sync.server" }
            )
            let emailField = try #require(
                hosting.descendants(NSTextField.self).first { $0.identifier?.rawValue == "sync.email" }
            )
            let passwordField = try #require(
                hosting.descendants(NSTextField.self).first { $0.identifier?.rawValue == "sync.password" }
            )
            let loginBtn = try #require(
                hosting.descendants(NativeCustomButton.self).first { $0.titleText == L10n.tr("Sign In") }
            )
            #expect(!loginBtn.isEnabled)

            // Simulate AutoFill / password manager populating fields directly via stringValue/AXValue.
            emailField.stringValue = "user@example.com"
            #expect(!loginBtn.isEnabled)
            passwordField.stringValue = "master-secret"
            #expect(loginBtn.isEnabled)

            // Edit sync server without pressing Return before clicking Sign In.
            #expect(window.makeFirstResponder(serverField))
            let serverEditor = try #require(serverField.currentEditor())
            serverEditor.selectAll(nil)
            serverEditor.insertText("http://127.0.0.1:1")
            #expect(model.settings.syncServer == "https://old.example.test")

            let loginClick = Self.click(loginBtn, in: window)
            #expect(loginClick.hit === loginBtn)
            hosting.layoutSubtreeIfNeeded()

            // Server edit was committed and immediate progress UI is visible while signing in.
            #expect(model.settings.syncServer == "http://127.0.0.1:1")
            #expect(!hosting.descendants(NSProgressIndicator.self).isEmpty)
            let labelsWhileBusy = hosting.descendants(NSTextField.self).map(\.stringValue)
            #expect(labelsWhileBusy.contains(L10n.tr("Signing in…")))

            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                if case .failed = model.sync.state { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            if case let .failed(message) = model.sync.state {
                #expect(!message.isEmpty)
            } else {
                Issue.record("Expected sync sign-in against closed port to fail, got \(model.sync.state)")
            }
            try await Task.sleep(for: .milliseconds(100))
            hosting.layoutSubtreeIfNeeded()
            #expect(hosting.descendants(NSProgressIndicator.self).isEmpty)
        }
    }

    @Test func showDoesNotTriggerOnChangeOnEditableField() {
        let (_, field) = SettingsKit.field("initial", placeholder: "", width: 200, id: "test.show")
        var changes: [String] = []
        field.onChange = { changes.append($0) }
        field.show("from-model")
        #expect(field.stringValue == "from-model")
        #expect(changes.isEmpty)
        field.stringValue = "from-autofill"
        #expect(changes == ["from-autofill"])
    }
}
