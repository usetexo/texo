import AppKit
import TexoCore
import SwiftUI

///
enum AppTheme {
    /// Apple HIG (Color, Accessibility): every custom color needs a variant for
    /// the system's **Increase Contrast** setting. macOS reports it through the
    /// drawing appearance (a high-contrast `aqua` / `darkAqua`), which is what
    /// `bestMatch(from:)` checks. Probes cannot switch the system setting, so
    /// `TEXO_PROBE_INCREASE_CONTRAST=1` forces the variants in a probe run.
    static func increasesContrast(_ appearance: NSAppearance) -> Bool {
        if probeIncreasesContrast { return true }
        switch appearance.bestMatch(from: [.aqua, .darkAqua,
                                           .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua]) {
        case .accessibilityHighContrastAqua?, .accessibilityHighContrastDarkAqua?: return true
        default: return false
        }
    }

    private static let probeIncreasesContrast: Bool = {
        let env = ProcessInfo.processInfo.environment
        return env["TEXO_PROBE"] != nil && env["TEXO_PROBE_INCREASE_CONTRAST"] != nil
    }()

    /// Resolve both ink and the surface it sits on in the drawing appearance.
    /// `increased` is the Increase Contrast variant (dark, light); without it
    /// the color is the same in both contrast settings.
    static func pair(_ dark: UInt32, _ light: UInt32, increased: (UInt32, UInt32)? = nil) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            var value = isDark ? dark : light
            if let increased, increasesContrast(appearance) { value = isDark ? increased.0 : increased.1 }
            return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                           green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }

    private static func pair(_ values: (UInt32, UInt32), increased: (UInt32, UInt32)? = nil) -> Color {
        pair(values.0, values.1, increased: increased)
    }

    /// Translucent ink, resolved per appearance, for quiet fills layered over
    /// another token surface (chips, edges).
    /// `increased` holds the Increase Contrast alphas (dark, light).
    static func tint(_ dark: UInt32, _ darkAlpha: CGFloat, _ light: UInt32, _ lightAlpha: CGFloat,
                     increased: (CGFloat, CGFloat)? = nil) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let value = isDark ? dark : light
            var alpha = isDark ? darkAlpha : lightAlpha
            if let increased, increasesContrast(appearance) { alpha = isDark ? increased.0 : increased.1 }
            return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                           green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: alpha)
        })
    }

    static func flagship(_ state: DesignTokens.State) -> Color {
        let value = statusRGB(state)
        return pair(value.dark, value.light, increased: boosted(value.dark, value.light))
    }

    /// Mac status colors (v2.6, 2026-12-04, "clean and bright"): **the app
    /// icon's palette** (`tool/make-icon.swift`, DS-25), unified in `DesignTokens`
    /// (`design-tokens.json` v2). Running is the icon's sky blue, waiting and passed
    /// are its amber and green tags, failed is its pink tag's hue taken deeper so it
    /// still reads as an error. The terminal's red / green / yellow / bright blue are
    /// these exact values (`TerminalPalette`), so "failed" is one red everywhere.
    /// Every one is ≥ 4.5:1 on every row surface
    /// (`ThemeContrastTests.readableInkOnEveryRowSurface`).
    static func statusRGB(_ state: DesignTokens.State) -> (dark: UInt32, light: UInt32) {
        (state.rgb, state.lightRGB)
    }

    /// Increase Contrast variant of a colored ink: `DesignTokens.IncreaseContrast.boostRatio`
    /// of the way to white in dark mode, to black in light mode. Keeps the hue, so status
    /// colors stay distinguishable, and lifts them clear of the stronger row fills.
    static func boosted(_ dark: UInt32, _ light: UInt32) -> (UInt32, UInt32) {
        func toward(_ value: UInt32, _ target: UInt32, _ amount: Double) -> UInt32 {
            var out: UInt32 = 0
            for shift in [UInt32(16), 8, 0] {
                let a = Double((value >> shift) & 255), b = Double((target >> shift) & 255)
                out |= UInt32((a + (b - a) * amount).rounded()) << shift
            }
            return out
        }
        let ratio = DesignTokens.IncreaseContrast.boostRatio
        return (toward(dark, 0xFFFFFF, ratio), toward(light, 0x000000, ratio))
    }

    private static func boosted(_ values: (UInt32, UInt32)) -> (UInt32, UInt32) {
        boosted(values.0, values.1)
    }

    static func tagTint(_ color: SidebarLayout.TagColor?) -> Color {
        switch color {
        case nil: mutedText
        case .red: pair(0xF59292, 0x955057)
        case .orange: pair(0xF2B075, 0x805736)
        case .yellow: pair(0xE6D17A, 0x76602C)
        case .green: pair(0x94C996, 0x426A4C)
        case .teal: pair(0x7DCCC7, 0x3A6B68)
        case .blue: pair(0x9CBFE8, 0x4D6483)
        case .purple: pair(0xC2A6E8, 0x6D577F)
        case .pink: pair(0xE89EC4, 0x87546C)
        }
    }
    // Media overlays keep a dark scrim over arbitrary page and thumbnail pixels.
    static let mediaScrim = Color.black
    static let onMedia = Color.white
    static let shadow = Color(nsColor: .shadowColor)
    static let insetFill = pair(DesignTokens.ColorPair.insetFill)
    static let onControlPrimary = Color.white
    static let controlPrimaryHover = pair(DesignTokens.ColorPair.controlPrimaryHover)
    static let controlPrimary = pair(DesignTokens.ColorPair.controlPrimary)
    static let inlineCode = pair(0xC7D9F5, 0x394F70)
    static let accent = pair(DesignTokens.ColorPair.accent, increased: boosted(DesignTokens.ColorPair.accent))
    /// The accent's raw values for the terminal palette (`TerminalPalette`).
    /// `ThemeContrastTests.terminalPaletteIsReadable` pins the two together.
    static let accentRGB: (dark: UInt32, light: UInt32) = DesignTokens.ColorPair.accent
    /// Body text of the agent pane and the terminal's default foreground: one
    /// reading ink for everything a session prints (v2.6).
    static let readingInkRGB: (dark: UInt32, light: UInt32) = DesignTokens.ColorPair.readingInk
    static let readingInk = pair(DesignTokens.ColorPair.readingInk)
    static let accentSoft = pair(DesignTokens.ColorPair.accentSoft, increased: boosted(DesignTokens.ColorPair.accentSoft))
    /// Accent as **text** on the sidebar (the restore row): one step
    /// darker (light) / lighter (dark) than the accent, ≥ 4.5:1 there.
    static let accentInk = pair(DesignTokens.ColorPair.accentInk, increased: DesignTokens.IncreaseContrast.accentInk)
    /// Mac shell surfaces, hierarchy sidebar < canvas < surface < hover <
    /// selected. Android keeps `DesignTokens.Color`. Every ink in
    /// `ThemeContrastTests.readableInkOnEveryRowSurface` keeps ≥ 4.5:1 on these.
    ///
    /// Dark is **neutral gray at mainstream brightness** (v3.5, 2026-12-06): canvas
    /// (also the terminal background) `#1F1F1F`, sidebar `#181818` — the same
    /// moved to this brightness with a slight cool cast (`#1B1E24` / `#16181D`);
    /// after a side-by-side the user picked plain neutral. Only the surfaces are
    /// neutral: inks keep their cool cast and the selected row keeps the brand
    /// blue wash, so the one colored thing in the shell is still the selection. Brand recognition
    /// comes from the accent, the icon palette and the layout, not from an
    /// unusually dark base. v2.7's navy-black (`#0D1018` / `#090C12`, from the
    /// Antigravity CLI reference) read darker and colder than everything around
    /// it, flattened card / hover / selection steps (and on projectors and
    /// compressed screenshots), and sat oddly next to system-gray menus.
    ///
    /// The ceiling is contrast: every ink in `readableInkOnEveryRowSurface`
    /// must stay ≥ 4.5:1 on every surface; the tightest pair is the accent on
    /// `surfaceSelected` (4.67:1). Lighter than this needs dimmer inks first.
    /// Light keeps its values.
    static let sidebar = pair(DesignTokens.Color.sidebar, DesignTokens.ColorLight.sidebar)
    static let canvasRGB: (dark: UInt32, light: UInt32) = DesignTokens.MacShell.canvas
    static let canvas = pair(DesignTokens.MacShell.canvas)
    static let toolCanvas = pair(DesignTokens.MacShell.toolCanvas)
    static let shellEdge = tint(0xFFFFFF, 0.10, 0x000000, 0.05, increased: (0.30, 0.30))
    static let shellShadow = Color.black.opacity(0.08)
    static let surface = pair(DesignTokens.Color.surface, DesignTokens.ColorLight.surface)
    static let surfaceHover = pair(DesignTokens.Color.surfaceHover, DesignTokens.ColorLight.surfaceHover)
    static let surfaceSelected = pair(DesignTokens.Color.surfaceSelected, DesignTokens.ColorLight.surfaceSelected)
    static let floatingCard = pair(0x2C2C2C, 0xFFFFFF)
    static let floatingCardEdge = tint(0xFFFFFF, 0.11, 0x000000, 0.12, increased: (0.32, 0.32))
    /// Sidebar row fills: opaque, on the opaque `sidebar` base (v2.4,
    /// 2026-12-04). The sidebar is Texo's own surface, the same on every macOS
    /// version: no system material, no Liquid Glass. Those change look from
    /// one macOS release to the next (the `.sidebar` material is a lighter gray
    /// on macOS 26 than on 15, and dropped muted text on a selected row to
    /// 3.1:1), so colors picked against them stop holding. On fixed tokens
    /// every ink's contrast is exact and tested
    /// (`ThemeContrastTests.readableInkOnEveryRowSurface`).
    ///
    /// Increase Contrast darkens (light) / lightens (dark) each fill about
    /// one more step (HIG: "significantly higher visual differentiation").
    static let sidebarHover = pair(DesignTokens.MacShell.sidebarHover, increased: DesignTokens.IncreaseContrast.sidebarHover)
    /// The selected row (v2.5, "quiet workbench"): a light wash of the brand
    /// blue (the app icon's blue) with a 2-point `sidebarSelectionRail` on its
    /// leading edge, like a terminal caret. Flat: no raised pill, no shadow.
    /// Selection is the one place the shell itself takes color; everything
    /// else colored in the sidebar is a status.
    static let sidebarSelected = pair(DesignTokens.MacShell.sidebarSelected, increased: DesignTokens.IncreaseContrast.sidebarSelected)
    static let sidebarSelectionRail = accent
    /// Quiet fill for secondary sidebar chips (current workspace), one step
    /// below the selection. Same navy family as `sidebarSelected` (2026-12-04):
    /// it used to be white 7% over the sidebar, which came out a neutral
    /// `#1C1D21` next to the blue row selection — two "current" looks in one
    /// column. Luminance is unchanged from that white tint, so it stays a step
    /// quieter than the selected row.
    static let sidebarChip = pair(DesignTokens.MacShell.sidebarChip, increased: DesignTokens.IncreaseContrast.sidebarChip)
    /// Edge of the restore row: only with Increase Contrast.
    static let restoreBannerEdge = tint(0x4C9EFF, 0, 0x1F5FD6, 0, increased: (0.6, 0.6))
    /// Rows open in the right column: a half step toward hover.
    static let sidebarPinned = pair(DesignTokens.MacShell.sidebarPinned, increased: DesignTokens.IncreaseContrast.sidebarPinned)
    static let field = pair(DesignTokens.MacShell.field, increased: DesignTokens.IncreaseContrast.field)
    static let settingsSwatchGeneral = pair(0x4C9EFF, 0x1F5FD6)
    static let settingsSwatchAgent = pair(0xA78BFF, 0x6A4BD8)
    static let settingsSwatchTexoAgent = pair(0x2DD4CF, 0x087C85)
    static let settingsSwatchWeb = pair(0x5ED39A, 0x0B7040)
    static let settingsSwatchSync = pair(0x7BA4E8, 0x3B68B8)
    static let settingsSwatchArchive = pair(0xB89B72, 0x7D6544)
    static let settingsSwatchAbout = pair(0xA3ABB8, 0x6C737F)
    static let stateWaiting = flagship(.waiting)
    static let stateBusy = flagship(.running)
    static let stateFailed = flagship(.blocked)
    static let statePassed = flagship(.passed)
    static let stateIdle = flagship(.paused)
    static let stateScheduled = stateIdle
    static let source = pair(DesignTokens.ColorPair.source, increased: boosted(DesignTokens.ColorPair.source))

    static let priorityHigh = pair(DesignTokens.ColorPair.priorityHigh, increased: boosted(DesignTokens.ColorPair.priorityHigh))
    static let priorityNormal = stateWaiting
    static let priorityLow = stateIdle
    static let suspendMark = stateIdle

    static func subagentInk(_ task: AgentBackgroundTask) -> Color {
        if task.isFailed { return stateFailed }
        if task.needsReply || task.state == "waiting" || task.isPartial { return stateWaiting }
        switch task.state {
        case "running", "starting": return stateBusy
        case "completed": return statePassed
        default: return stateIdle
        }
    }

    static func sessionInk(_ state: SessionState) -> Color? {
        switch state {
        case .waiting: stateWaiting
        case .busy: stateBusy
        case let .exited(code) where code != 0: stateFailed
        default: nil
        }
    }

    ///
    ///
    ///
    ///
    private static let profileColors = [
        pair(0x9CC0E8, 0x4D6483), // Blue
        pair(0xA6D0A0, 0x426A4C), // Green
        pair(0xE0B48C, 0x805736), // Orange
        pair(0xC4AAE0, 0x6D577F), // Purple
        pair(0x8FCBC6, 0x3A6B68), // Teal
        pair(0xE8AEBC, 0x87546C), // Pink
    ]

    static func profileColor(_ index: Int) -> Color {
        profileColors.indices.contains(index) ? profileColors[index] : profileColors[0]
    }

    ///
    static let chip = text.opacity(0.10)

    /// Separators: few and light (v2.5); where space can separate, there is
    /// no line. Increase Contrast makes them clearly visible.
    static let hairline = tint(0xFFFFFF, 0.09, 0x000000, 0.09, increased: (0.30, 0.30))
    /// Text steps. Dark `text` is a touch below near-white (`#EEF2F8` →
    /// `#E6EAF0`, v3.1) to soften glare on the brighter shell.
    static let text = pair(DesignTokens.ColorPair.text, increased: DesignTokens.IncreaseContrast.text)
    /// Agent Markdown emphasis needs contrast against readingInk even in standard appearance.
    static let strongText = pair(DesignTokens.IncreaseContrast.text)
    static let mutedText = pair(DesignTokens.ColorPair.mutedText, increased: DesignTokens.IncreaseContrast.mutedText)
    static let faintText = pair(DesignTokens.ColorPair.faintText, increased: DesignTokens.IncreaseContrast.faintText)

    ///
    ///
    static let topBarHeight: CGFloat = 40

    /// Named SF Symbol glyph and icon-box monogram sizes (DS-05: SF Symbols and
    /// < 10 pt icon corner/monogram badges are outside the seven text-scale steps).
    enum IconSize {
        static let micro: CGFloat = 6   // compact disclosure chevron in change badge
        static let mini: CGFloat = 7    // bold disclosure chevron in section header badge
        static let xs: CGFloat = 8      // inline chevron / checkmark symbol
        static let sm: CGFloat = 9      // compact close / chevron / arrow symbol
        static let badge: CGFloat = 9   // DS-05 < 10 pt icon-box monogram ("OC") / micro badge count
        static let md: CGFloat = 15     // toolbar / row action symbol
        static let lg: CGFloat = 18     // attachment file symbol
        static let glyph: CGFloat = 21  // drawn "W" glyph inside 36x40 file preview icon box
        static let xl: CGFloat = 22     // empty-state placeholder symbol
        static let hero: CGFloat = 28   // disconnected/offline hero symbol
    }
}

///
///
enum TerminalPalette {
    struct Scheme: Sendable {
        let foreground: UInt32
        let background: UInt32
        let cursor: UInt32
        let cursorText: UInt32
        let selection: UInt32
        let selectionText: UInt32
        let ansi: [UInt32]
    }

    static func scheme(dark: Bool) -> Scheme {
        let bg = AppTheme.canvasRGB
        if dark {
            return Scheme(
                foreground: AppTheme.readingInkRGB.dark,
                background: bg.dark,
                cursor: AppTheme.accentRGB.dark,
                cursorText: bg.dark,
                selection: 0x2B4468,
                selectionText: 0xF2F2F2,
                ansi: [
                    0x2E3440, AppTheme.statusRGB(.blocked).dark, AppTheme.statusRGB(.passed).dark,
                    AppTheme.statusRGB(.waiting).dark, AppTheme.accentRGB.dark, 0xA78BFF, 0x2DD4CF,
                    AppTheme.readingInkRGB.dark,
                    0x8A93A3, 0xFF9BB3, 0x8FE6BB, 0xFFD877,
                    AppTheme.statusRGB(.running).dark, 0xC6B5FF, 0x6EE9E4, 0xFFFFFF,
                ]
            )
        }
        return Scheme(
            foreground: AppTheme.readingInkRGB.light,
            background: bg.light,
            cursor: AppTheme.accentRGB.light,
            cursorText: bg.light,
            selection: 0xCFE0FA,
            selectionText: 0x000000,
            ansi: [
                0x262626, AppTheme.statusRGB(.blocked).light, AppTheme.statusRGB(.passed).light,
                AppTheme.statusRGB(.waiting).light, AppTheme.accentRGB.light, 0x6A4BD8, 0x087C85,
                0xD4D4D4,
                0x6B6B6B, 0xC72A5A, 0x12784A, 0x935F00,
                AppTheme.statusRGB(.running).light, 0x7352D8, 0x067E87, 0xFFFFFF,
            ]
        )
    }

    static let dark = scheme(dark: true)
    static let light = scheme(dark: false)

    static func hex(_ value: UInt32) -> String { String(format: "%06X", value & 0xFFFFFF) }
}

/// AppKit side of the same tokens. The pure AppKit sidebar draws with these;
/// every value is the identical dynamic `NSColor` behind the `AppTheme` color,
/// so light/dark resolution happens at draw time in the view's appearance.
@MainActor
enum SidebarInk {
    static let sidebar = NSColor(AppTheme.sidebar)
    static let canvas = NSColor(AppTheme.canvas)
    static let toolCanvas = NSColor(AppTheme.toolCanvas)
    static let controlPrimary = NSColor(AppTheme.controlPrimary)
    static let controlPrimaryHover = NSColor(AppTheme.controlPrimaryHover)
    static let field = NSColor(AppTheme.field)
    static let text = NSColor(AppTheme.text)
    static let muted = NSColor(AppTheme.mutedText)
    static let faint = NSColor(AppTheme.faintText)
    static let accent = NSColor(AppTheme.accent)
    static let accentSoft = NSColor(AppTheme.accentSoft)
    /// Row fills on the sidebar (see `AppTheme.sidebarSelected`).
    static let surfaceHover = NSColor(AppTheme.sidebarHover)
    static let surfaceSelected = NSColor(AppTheme.sidebarSelected)
    static let chip = text.withAlphaComponent(0.10)
    static let markPlate = accent.withAlphaComponent(0.16)
    static let markPlateHot = accent.withAlphaComponent(0.26)
    static let workspaceChip = NSColor(AppTheme.sidebarChip)
    static let hairline = NSColor(AppTheme.hairline)
    static let selectionRail = NSColor(AppTheme.sidebarSelectionRail)
    static let guide = faint.withAlphaComponent(0.6)
    static let dropInto = accent.withAlphaComponent(0.24)
    static let dropTarget = accent.withAlphaComponent(0.12)
    static let pendingSelected = accent.withAlphaComponent(0.14)
    static let pinned = NSColor(AppTheme.sidebarPinned)
    /// "No fill": the row is transparent and the sidebar shows through.
    /// Knockouts drawn against it clear to the sidebar instead of painting a ring.
    static let noFill = NSColor.clear
    static let stateWaiting = NSColor(AppTheme.stateWaiting)
    static let stateBusy = NSColor(AppTheme.stateBusy)
    static let stateFailed = NSColor(AppTheme.stateFailed)
    static let statePassed = NSColor(AppTheme.statePassed)
    static let stateIdle = NSColor(AppTheme.stateIdle)
    static let priorityHigh = NSColor(AppTheme.priorityHigh)
    static let priorityNormal = NSColor(AppTheme.priorityNormal)
    static let priorityLow = NSColor(AppTheme.priorityLow)
    /// Line counts and file changes use the status inks, the same green and
    /// red as the terminal and the diff view (v2.6), not the system colors.
    static let added = statePassed
    static let removed = stateFailed

    private static var tagCache: [SidebarLayout.TagColor: NSColor] = [:]
    static func tag(_ color: SidebarLayout.TagColor?) -> NSColor {
        guard let color else { return muted }
        if let hit = tagCache[color] { return hit }
        let made = NSColor(AppTheme.tagTint(color))
        tagCache[color] = made
        return made
    }

    private static var flagshipCache: [DesignTokens.State: NSColor] = [:]
    static func flagship(_ state: DesignTokens.State) -> NSColor {
        if let hit = flagshipCache[state] { return hit }
        let made = NSColor(AppTheme.flagship(state))
        flagshipCache[state] = made
        return made
    }

    static func status(_ status: SidebarLayout.Status) -> NSColor {
        switch status {
        case .todo: stateIdle
        case .doing: stateBusy
        case .waiting: stateIdle
        case .done: statePassed
        }
    }

    static func session(_ state: SessionState) -> NSColor {
        switch state {
        case .waiting: stateWaiting
        case .busy: stateBusy
        case .scheduled: stateIdle
        case .idle: stateIdle
        case let .exited(code): code == 0 ? stateIdle : stateFailed
        }
    }

    static func sessionInk(_ state: SessionState) -> NSColor? {
        switch state {
        case .waiting: stateWaiting
        case .busy: stateBusy
        case let .exited(code) where code != 0: stateFailed
        default: nil
        }
    }

    static func subagent(_ task: AgentBackgroundTask) -> NSColor {
        if task.isFailed { return stateFailed }
        if task.needsReply || task.state == "waiting" || task.isPartial { return stateWaiting }
        switch task.state {
        case "running", "starting": return stateBusy
        case "completed": return statePassed
        default: return stateIdle
        }
    }
}

extension View {
    func shadow(_ elevation: MacElevation.Shadow) -> some View {
        shadow(color: AppTheme.shadow.opacity(elevation.opacity), radius: elevation.blur, x: 0, y: elevation.y)
    }
}
