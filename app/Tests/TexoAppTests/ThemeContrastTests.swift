import AppKit
import TexoCore
import Testing
@testable import TexoApp

@MainActor
@Suite(.serialized, AppKitTestScope())
struct ThemeContrastTests {
    @Test func attachedViewsRefreshCachedLayerColorsWhenWindowChanges() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 160),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let card = NativeSurfaceView(frame: window.contentRect(forFrameRect: window.frame))
        card.fillColor = NSColor(AppTheme.surface)
        card.borderColor = NSColor(AppTheme.mutedText)
        let bubble = TranscriptUserBubble(frame: card.bounds)
        let ring = BusyRingLayerView()
        let copy = AgentCodeCopyButton()
        window.contentView = card
        [bubble, ring, copy].forEach(card.addSubview)
        ring.configure(color: NSColor(AppTheme.stateBusy), spinning: false)
        let style = TranscriptUserBubbleStyle(font: .systemFont(ofSize: 13), foreground: NSColor(AppTheme.text),
            surface: NSColor(AppTheme.surfaceSelected), lineSpacing: 2, radius: 6, columnWidth: 320,
            margin: 8, gap: 4, turnGap: 4)
        _ = bubble.configure(text: "选中内容", width: 320, style: style, preserveSelection: false)
        bubble.textView.setSelectedRange(NSRange(location: 1, length: 1))

        for name in [NSAppearance.Name.aqua, .darkAqua, .aqua] {
            let appearance = try #require(NSAppearance(named: name))
            window.appearance = appearance
            card.displayIfNeeded()
            #expect(bubble.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == name)
            let stroke = (ring.layer?.sublayers?.first as? CAShapeLayer)?.strokeColor
            appearance.performAsCurrentDrawingAppearance {
                for (actual, ink) in [(card.layer?.backgroundColor, card.fillColor),
                    (card.layer?.borderColor, card.borderColor),
                    (bubble.subviews.first?.layer?.backgroundColor, style.surface),
                    (copy.layer?.backgroundColor, NSColor(AppTheme.surfaceHover)),
                    (stroke, NSColor(AppTheme.stateBusy))] {
                    #expect(actual == ink.cgColor)
                }
            }
            #expect(bubble.textView.selectedRange() == NSRange(location: 1, length: 1))
        }
    }

    @Test func conversationPaneReadsDarkModeFromItsWindow() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 120),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let model = AgentStreamModel(probeSessionID: "appearance")
        let pane = AgentStreamPaneNSView(model: model)
        defer { pane.stop(); model.detach() }
        window.contentView = pane
        for name in [NSAppearance.Name.aqua, .darkAqua, .aqua] {
            let appearance = try #require(NSAppearance(named: name))
            window.appearance = appearance
            pane.displayIfNeeded()
            #expect(pane.isDark == (name == .darkAqua))
        }
    }

    @Test func toolDetailsBelongToTheDisplayedApproval() throws {
        let frame = NSRect(x: 0, y: 0, width: 480, height: 180)
        let card = NativeApprovalCardView(frame: frame)
        func configure(_ id: String, input: String? = #"{"folder":"原始目录"}"#) {
            _ = card.configure(approval: .init(id: id, callID: "call", name: "mcp__drive__list_files",
                                               summary: "列出文件", rawInput: input),
                               agentLabel: "测试", style: .current, supportsSessionApproval: false,
                               connected: true, remote: nil, cwd: nil, width: frame.width, decide: { _ in })
        }
        configure("first")
        let button = try #require(card.subviews.compactMap { $0 as? NSButton }
            .first { $0.identifier?.rawValue == "agent-approval-details" })
        let documents = card.subviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTextView }
        let text = try #require(documents.first)
        #expect(text.string == "列出文件")
        button.performClick(nil)
        card.layoutSubtreeIfNeeded()
        #expect(text.string.contains("mcp__drive__list_files"))
        #expect(text.string.contains("原始目录"))
        configure("second")
        #expect(text.string == "列出文件")
        #expect(button.title == L10n.tr("View Tool Details"))
        for input: String? in [nil, "", "  ", "{}"] {
            configure("second", input: input)
            #expect(button.superview == nil)
        }
    }

    @Test func pendingApprovalKeepsWaitingBorderAndIconAcrossAppearanceChanges() throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 420, height: 160)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let card = NativeApprovalCardView(frame: frame)
        window.contentView = card
        _ = card.configure(approval: .init(id: "a", callID: "c", name: "shell", summary: "pwd"),
                           agentLabel: "测试", style: .current, supportsSessionApproval: false,
                           connected: true, remote: nil, cwd: nil, width: frame.width, decide: { _ in })
        let icon = try #require(card.subviews.compactMap { $0 as? NSImageView }.first)
        #expect(icon.image != nil)
        #expect(icon.accessibilityLabel() == L10n.tr("Approval Required"))
        var colors: [CGColor] = []
        for name in [NSAppearance.Name.aqua, .darkAqua, .aqua] {
            let appearance = try #require(NSAppearance(named: name))
            window.appearance = appearance
            card.displayIfNeeded()
            let border = try #require(card.layer?.borderColor)
            appearance.performAsCurrentDrawingAppearance {
                #expect(border == NativePanePalette.stateWaiting.withAlphaComponent(0.45).cgColor)
                #expect(icon.contentTintColor?.cgColor == NativePanePalette.stateWaiting.cgColor)
            }
            colors.append(border)
        }
        #expect(colors[0] != colors[1])
        #expect(colors[0] == colors[2])
    }

    /// Every row surface, the sidebar's own opaque fills included: the sidebar
    /// is a Texo surface, the same on every macOS version (design spec v2.4),
    /// so its contrast is exact here rather than measured on a system material.
    @Test func readableInkOnEveryRowSurface() throws {
        let appearances: [NSAppearance.Name] = [
            .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua
        ]
        let surfaces = [
            AppTheme.sidebar,
            AppTheme.canvas,
            AppTheme.toolCanvas,
            AppTheme.surface, AppTheme.surfaceHover, AppTheme.surfaceSelected,
            AppTheme.sidebarHover, AppTheme.sidebarSelected, AppTheme.sidebarPinned,
            AppTheme.sidebarChip
        ]
        let roles = [
            AppTheme.text, AppTheme.mutedText, AppTheme.faintText,
            AppTheme.accent, AppTheme.accentSoft, AppTheme.accentInk, AppTheme.statePassed, AppTheme.priorityHigh,
            AppTheme.source, AppTheme.stateFailed, AppTheme.stateWaiting, AppTheme.stateBusy, AppTheme.priorityLow,
        ]
        for name in appearances {
            let appearance = try #require(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                for surface in surfaces {
                    guard let background = NSColor(surface).usingColorSpace(.sRGB) else {
                        Issue.record("Surface could not be resolved in sRGB")
                        continue
                    }
                    for role in roles {
                        guard let ink = NSColor(role).usingColorSpace(.sRGB) else {
                            Issue.record("Ink could not be resolved in sRGB")
                            continue
                        }
                        let foreground = luminance(ink, on: background)
                        let base = luminance(background, on: background)
                        let ratio = contrastRatio(foreground, base)
                        #expect(ratio >= 4.5)
                    }
                }
            }
        }
    }

    @Test func runningBadgeAndDiffHeadingUseReadableInkOnTheirTintedSurfaces() throws {
        let plan = try #require(AgentTaskPlan(event: ["steps": [["step": "检查", "status": "in_progress"]]]))
        let card = TranscriptTaskPlanCardView(frame: .zero)
        let style = TranscriptProseStyle(prose: MarkdownDocumentView.style, columnWidth: 320, margin: 0, inset: 0, gap: 0)
        _ = card.configure(plan: .init(value: plan, expanded: true), style: style, width: 320, onToggle: {})
        let label = try #require(card.subviews.flatMap(\.subviews).compactMap { $0 as? NSTextField }
            .first { $0.stringValue == L10n.tr("In Progress") })
        let badgeInk = try #require(label.textColor)
        let diff = DiffRenderer.build(UnifiedDiff.parse("diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-old\n+new\n"))
        let heading = try #require(diff.body.string.range(of: "@@"))
        let attributes = diff.body.attributes(at: NSRange(heading, in: diff.body.string).location, effectiveRange: nil)
        let headingInk = try #require(attributes[.foregroundColor] as? NSColor)
        let headingFill = try #require(attributes[.backgroundColor] as? NSColor)

        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                #expect(badgeInk.usingColorSpace(.sRGB) == NSColor(AppTheme.stateBusy).usingColorSpace(.sRGB))
                for (ink, fill) in [(badgeInk, card.fillColor), (headingInk, headingFill)] {
                    guard let canvas = NSColor(AppTheme.canvas).usingColorSpace(.sRGB),
                          let fg = ink.usingColorSpace(.sRGB), let tint = fill.usingColorSpace(.sRGB) else {
                        Issue.record("Unresolvable theme color")
                        continue
                    }
                    let alpha = tint.alphaComponent
                    let background = NSColor(srgbRed: tint.redComponent * alpha + canvas.redComponent * (1 - alpha),
                        green: tint.greenComponent * alpha + canvas.greenComponent * (1 - alpha),
                        blue: tint.blueComponent * alpha + canvas.blueComponent * (1 - alpha), alpha: 1)
                    let a = luminance(fg, on: background)
                    let b = luminance(background, on: background)
                    let ratio = contrastRatio(a, b)
                    #expect(ratio >= 4.5)
                }
            }
        }
    }

    /// The terminal palette (v2.6): every foreground color reads ≥ 4.5:1 on the
    /// terminal background, and red / green / yellow / blue are exactly the
    /// Mac status and accent values (`AppTheme.statusRGB`), so shell output and
    /// the app say "failed" in one red. ANSI 0, 7 and 15 serve mostly as backgrounds and are skipped.
    @Test func terminalPaletteIsReadable() {
        func ratio(_ ink: UInt32, _ base: UInt32) -> Double {
            func lum(_ value: UInt32) -> Double {
                [16, 8, 0].map { shift -> Double in
                    let c = Double((value >> UInt32(shift)) & 255) / 255
                    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
                }.enumerated().map { [0.2126, 0.7152, 0.0722][$0.offset] * $0.element }.reduce(0, +)
            }
            let a = lum(ink), b = lum(base)
            return (max(a, b) + 0.05) / (min(a, b) + 0.05)
        }
        for scheme in [TerminalPalette.dark, TerminalPalette.light] {
            #expect(scheme.ansi.count == 16)
            #expect(ratio(scheme.foreground, scheme.background) >= 4.5)
            #expect(ratio(scheme.selectionText, scheme.selection) >= 4.5)
            for index in scheme.ansi.indices where ![0, 7, 15].contains(index) {
                #expect(ratio(scheme.ansi[index], scheme.background) >= 4.5, "ANSI \(index)")
            }
        }
        let dark = TerminalPalette.dark.ansi
        #expect(dark[1] == AppTheme.statusRGB(.blocked).dark)
        #expect(dark[2] == AppTheme.statusRGB(.passed).dark)
        #expect(dark[3] == AppTheme.statusRGB(.waiting).dark)
        #expect(dark[4] == AppTheme.accentRGB.dark)
        #expect(dark[12] == AppTheme.statusRGB(.running).dark)
        let light = TerminalPalette.light.ansi
        #expect(light[1] == AppTheme.statusRGB(.blocked).light)
        #expect(light[2] == AppTheme.statusRGB(.passed).light)
        #expect(light[3] == AppTheme.statusRGB(.waiting).light)
        #expect(light[4] == AppTheme.accentRGB.light)
        #expect(light[12] == AppTheme.statusRGB(.running).light)
        #expect(TerminalPalette.dark.foreground == AppTheme.readingInkRGB.dark)
        for (name, raw) in [(NSAppearance.Name.darkAqua, AppTheme.accentRGB.dark), (.aqua, AppTheme.accentRGB.light)] {
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                guard let accent = NSColor(AppTheme.accent).usingColorSpace(.sRGB) else {
                    Issue.record("Accent could not be resolved in sRGB")
                    return
                }
                let packed = [accent.redComponent, accent.greenComponent, accent.blueComponent]
                    .reduce(UInt32(0)) { $0 << 8 | UInt32(($1 * 255).rounded()) }
                #expect(packed == raw, "accentRGB matches AppTheme.accent in \(name.rawValue)")
            }
        }
    }

    @Test func deletedLineNumberIsLegibleInBothAppearances() throws {
        let gutter = DiffGutter(frame: NSRect(x: 0, y: 0, width: 62, height: 40))
        gutter.rows = [DiffRenderer.Row(oldNumber: 8888, reference: 8888)]
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            gutter.appearance = appearance
            let image = try #require(gutter.bitmapImageRepForCachingDisplay(in: gutter.bounds))
            gutter.cacheDisplay(in: gutter.bounds, to: image)
            let background = try #require(image.colorAt(x: 0, y: 0)?.usingColorSpace(.sRGB))
            let base = luminance(background, on: background)
            #expect(name == .aqua ? base > 0.8 : base < 0.05)
            var maximum: CGFloat = 1
            for y in 0..<image.pixelsHigh {
                for x in 0..<image.pixelsWide {
                    guard let pixel = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    let ink = luminance(pixel, on: background)
                    maximum = max(maximum, contrastRatio(ink, base))
                }
            }
            #expect(maximum >= 4.5)
        }
    }

    @Test func updateControlsKeepContrastInBothThemesAndIncreasedContrast() throws {
        let appearances: [NSAppearance.Name] = [
            .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua
        ]
        for name in appearances {
            let appearance = try #require(NSAppearance(named: name))
            appearance.performAsCurrentDrawingAppearance {
                let pairs: [(NSColor, NSColor)] = [
                    (NSColor(AppTheme.accent), NSColor(AppTheme.sidebar)),
                    (NSColor(AppTheme.accent), NSColor(AppTheme.canvas)),
                    (NSColor(AppTheme.stateFailed), NSColor(AppTheme.sidebar)),
                    (NSColor(AppTheme.stateFailed), NSColor(AppTheme.canvas)),
                ]
                for (foreground, background) in pairs {
                    guard let ink = foreground.usingColorSpace(.sRGB),
                          let fill = background.usingColorSpace(.sRGB) else {
                        Issue.record("Unresolvable update control color")
                        continue
                    }
                    let ratio = contrastRatio(luminance(ink, on: fill), luminance(fill, on: fill))
                    #expect(ratio >= 4.5)
                }
            }
        }
    }

    /// WCAG 2.x relative-luminance contrast ratio kept outside `#expect` macro expansion.
    private func contrastRatio(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
        (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private func luminance(_ color: NSColor, on background: NSColor) -> CGFloat {
        func linear(_ ink: CGFloat, _ base: CGFloat) -> CGFloat {
            let channel = ink * color.alphaComponent + base * (1 - color.alphaComponent)
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(color.redComponent, background.redComponent)
             + 0.7152 * linear(color.greenComponent, background.greenComponent)
             + 0.0722 * linear(color.blueComponent, background.blueComponent)
    }
}
