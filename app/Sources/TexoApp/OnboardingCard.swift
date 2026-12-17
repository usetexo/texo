import AppKit
import TexoCore
import SwiftUI

/// The first session is local to the selected project and detected CLI.
///
struct OnboardingCard: View {
    let directory: String
    @ObservedObject var tools: AgentTools
    let onLaunchProgram: (WorkspaceModel.NewSessionProgram, String?) -> Void
    @State private var project: URL? = nil
    let onDismiss: () -> Void

    private var detectedCLIs: [OnboardingCLIRecommendation.DetectedCLI] {
        OnboardingCLIRecommendation.detectedCLIs(from: tools.statuses)
            .filter { $0.id != "deepseek-tui" || $0.onPath }
    }

    private var recommendedProgram: WorkspaceModel.NewSessionProgram {
        guard let toolID = OnboardingCLIRecommendation.recommendedToolID(from: tools.statuses) else {
            return .shell
        }
        return Self.program(for: toolID)
    }

    static func program(for toolID: String) -> WorkspaceModel.NewSessionProgram {
        switch toolID {
        case "claude": .claudePanel
        case "codex": .codexPanel
        case "opencode": .opencodePanel
        case "deepseek": .deepseek
        case "deepseek-tui": .deepseekTui
        case "kimi": .kimi
        case "grok": .grokPanel
        case "minimax": .minimax
        case "antigravity": .antigravityPanel
        default: .shell
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.treeIndent) {
            HStack {
                Text(L10n.tr("Get started with Texo")).font(.headline)
                Spacer()
                Button(L10n.tr("Dismiss guide"), action: onDismiss).buttonStyle(.link)
            }
            HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Space.small) {
                Button("Open Project Folder…", action: chooseFolder).buttonStyle(.borderedProminent)
                Text(((project?.path ?? directory) as NSString).abbreviatingWithTildeInPath)
                    .lineLimit(1).truncationMode(.middle).font(.caption).foregroundStyle(AppTheme.mutedText)
            }
            HStack(spacing: DesignTokens.Space.small) {
                Button(recommendedProgram == .shell ? L10n.tr("Open local terminal") : L10n.tr("Start with %@", recommendedProgram.label)) {
                    onLaunchProgram(recommendedProgram, project?.path)
                }
                if recommendedProgram != .shell {
                    Button(L10n.tr("Local terminal")) { onLaunchProgram(.shell, project?.path) }
                }

            }
            cliScanSection
        }
        .padding(DesignTokens.Space.regular)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppTheme.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.large))
        .onAppear {
            if tools.statuses.isEmpty && !tools.checking { tools.scanInstalledOffline() }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Project"
        panel.directoryURL = project ?? URL(fileURLWithPath: directory)
        panel.begin { result in
            if result == .OK { project = panel.url }
        }
    }

    @ViewBuilder
    private var cliScanSection: some View {
        if tools.statuses.isEmpty && tools.checking {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L10n.tr("Checking for AI command-line tools on this Mac…"))
                    .font(.system(size: MacType.secondary))
                    .foregroundStyle(AppTheme.mutedText)
            }
        } else if detectedCLIs.isEmpty {
            HStack {
                Text(L10n.tr("No AI command-line tools detected")).foregroundStyle(AppTheme.mutedText)
                Button(L10n.tr("Scan again")) { tools.scanInstalledOffline() }.buttonStyle(.link)
            }.font(.caption)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.tr("Installed tools (click to launch):"))
                    .font(.system(size: MacType.caption))
                    .foregroundStyle(AppTheme.mutedText)
                FlowChipRow(items: detectedCLIs) { cli in
                    Button {
                        onLaunchProgram(Self.program(for: cli.id), project?.path)
                    } label: {
                        HStack(spacing: DesignTokens.Space.small) {
                            Circle()
                                .fill(AppTheme.statePassed)
                                .frame(width: 6, height: 6)
                            Text(cli.name)
                                .font(.system(size: MacType.secondary, weight: .medium))
                            if let version = cli.version {
                                Text(version)
                                    .font(.system(size: MacType.caption, design: .monospaced))
                                    .foregroundStyle(AppTheme.mutedText)
                            }
                        }
                        .padding(.horizontal, DesignTokens.Space.treeIndent)
                        .padding(.vertical, DesignTokens.Space.tight)
                        .background(AppTheme.canvas, in: Capsule())
                        .overlay(Capsule().stroke(AppTheme.hairline, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

private struct FlowChipRow<Item: Identifiable, Content: View>: View {
    let items: [Item]
    let content: (Item) -> Content

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(items) { item in
                    content(item)
                }
            }
        }
    }
}
