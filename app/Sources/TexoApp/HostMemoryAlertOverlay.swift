import AppKit
import Combine
import TexoCore
import SwiftUI

struct HostMemoryOverlayEntry: Identifiable, Equatable {
    let id: UUID
    let source: String
    let notice: HostMemoryNotice
    let diagnostics: String
    let occurrences: Int
}

/// Observes only FeedbackCenter so host-memory alerts never invalidate WorkspaceModel or content panes.
@MainActor
final class HostMemoryOverlayViewModel: ObservableObject {
    @Published private(set) var activeEntry: HostMemoryOverlayEntry?
    private var dismissedSources: Set<String> = []
    private var cancellables: Set<AnyCancellable> = []
    private weak var model: WorkspaceModel?
    private weak var window: WindowState?

    init(model: WorkspaceModel, window: WindowState) {
        self.model = model
        self.window = window
        refresh()
        model.feedback.changes
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        window.objectWillChange
            .filter { [weak self] in
                guard let self, let model = self.model else { return false }
                return model.feedback.items.contains { $0.source.hasPrefix("host-memory:") }
            }
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
    }

    func dismissCurrent() {
        guard let source = activeEntry?.source else { return }
        dismissedSources.insert(source)
        refresh()
    }

    private func refresh() {
        guard let model, let window else {
            activeEntry = nil
            return
        }
        let currentWorkspace = model.workspaceID(of: window)
        let hostItems = model.feedback.items.filter { item in
            guard item.source.hasPrefix("host-memory:") else { return false }
            let scope = item.scope
            let orphaned = scope.workspace.map { model.workspaces.index(of: $0) == nil } == true
            return orphaned ? scope.window == window.id
                : scope.includes(workspace: currentWorkspace, window: window.id)
        }
        let activeSources = Set(hostItems.map(\.source))
        dismissedSources.formIntersection(activeSources)

        let next = hostItems.first { !dismissedSources.contains($0.source) }.flatMap { item in
            HostMemoryNotice.parseFromFeedback(
                source: item.source,
                title: item.title,
                message: item.message,
                diagnostics: item.diagnostics
            ).map { notice in
                HostMemoryOverlayEntry(
                    id: item.id,
                    source: item.source,
                    notice: notice,
                    diagnostics: item.diagnostics,
                    occurrences: item.occurrences
                )
            }
        }
        if activeEntry != next {
            activeEntry = next
        }
    }
}

/// Non-layout-shifting bottom-right floating alert shown when host memory hits the launch limit.
struct HostMemoryAlertOverlay: View {
    private static let contentIndent = DesignTokens.minimumTarget + DesignTokens.Space.small
    @StateObject private var presentation: HostMemoryOverlayViewModel
    @State private var showsDetails = false

    init(model: WorkspaceModel, window: WindowState) {
        _presentation = StateObject(wrappedValue: HostMemoryOverlayViewModel(model: model, window: window))
    }

    var body: some View {
        if let entry = presentation.activeEntry {
            card(for: entry)
                .padding(16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .animation(.easeOut(duration: MacMotion.fade), value: presentation.activeEntry?.id)
        }
    }

    private func card(for entry: HostMemoryOverlayEntry) -> some View {
        let notice = entry.notice
        return VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            headerRow(title: notice.title)

            Text(notice.message)
                .font(.system(size: MacType.caption))
                .foregroundStyle(AppTheme.text.opacity(0.88))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(.leading, Self.contentIndent)

            if let usedRatio = notice.usedRatio, let summary = notice.thresholdSummary {
                progressRow(usedRatio: usedRatio, summary: summary)
            }

            actionsRow(autoClearHint: notice.autoClearHint)

            if showsDetails {
                detailsPanel(for: entry)
            }
        }
        .padding(.horizontal, DesignTokens.Space.treeIndent)
        .padding(.vertical, 12)
        .frame(maxWidth: 392, alignment: .leading)
        .background(cardBackground)
        .overlay(cardBorder)
        .shadow(MacElevation.floating)
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.large)
            .fill(AppTheme.surface)
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.large)
            .strokeBorder(AppTheme.stateWaiting.opacity(0.55), lineWidth: 1)
    }

    private func headerRow(title: String) -> some View {
        HStack(alignment: .center, spacing: DesignTokens.Space.small) {
            Image(systemName: "exclamationmark")
                .font(.system(size: MacType.caption, weight: .bold))
                .foregroundStyle(AppTheme.stateWaiting)
                .frame(width: DesignTokens.minimumTarget, height: DesignTokens.minimumTarget)
                .background(Circle().fill(AppTheme.stateWaiting.opacity(0.20)))

            Text(title)
                .font(.system(size: MacType.secondary, weight: .semibold))
                .foregroundStyle(AppTheme.text)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Button {
                showsDetails = false
                presentation.dismissCurrent()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: MacType.footnote, weight: .semibold))
                    .foregroundStyle(AppTheme.mutedText)
                    .frame(width: DesignTokens.minimumTarget, height: DesignTokens.minimumTarget)
                    .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.small).fill(AppTheme.surfaceHover.opacity(0.8)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.tr("Dismiss memory limit notice"))
        }
    }

    private func progressRow(usedRatio: Double, summary: String) -> some View {
        HStack(spacing: 8) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(AppTheme.hairline.opacity(0.8))
                    Capsule()
                        .fill(AppTheme.stateWaiting)
                        .frame(width: max(6, proxy.size.width * usedRatio))
                }
            }
            .frame(height: 5)

            Text(summary)
                .font(.system(size: MacType.footnote, weight: .semibold).monospacedDigit())
                .foregroundStyle(AppTheme.stateWaiting)
                .fixedSize()
        }
        .padding(.leading, Self.contentIndent)
    }

    private func actionsRow(autoClearHint: String) -> some View {
        HStack(spacing: 8) {
            Button(showsDetails ? "Hide Details" : "View Details") {
                showsDetails.toggle()
            }
            .buttonStyle(.plain)
            .font(.system(size: MacType.caption, weight: .medium))
            .foregroundStyle(AppTheme.stateWaiting)
            .padding(.horizontal, DesignTokens.Space.treeIndent)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium).fill(AppTheme.stateWaiting.opacity(0.18)))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium)
                    .strokeBorder(AppTheme.stateWaiting.opacity(0.45), lineWidth: 1)
            )

            Button(L10n.tr("Got it")) {
                showsDetails = false
                presentation.dismissCurrent()
            }
            .buttonStyle(.plain)
            .font(.system(size: MacType.caption, weight: .medium))
            .foregroundStyle(AppTheme.text.opacity(0.88))
            .padding(.horizontal, DesignTokens.Space.treeIndent)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium).fill(AppTheme.surfaceHover))
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.medium)
                    .strokeBorder(AppTheme.hairline, lineWidth: 1)
            )

            Spacer(minLength: 4)

            Text(autoClearHint)
                .font(.system(size: MacType.footnote))
                .foregroundStyle(AppTheme.mutedText)
                .lineLimit(1)
        }
        .padding(.leading, Self.contentIndent)
    }

    private func detailsPanel(for entry: HostMemoryOverlayEntry) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.small) {
            if entry.occurrences > 1 {
                Text(L10n.tr("Launch requests deferred: %lld", entry.occurrences))
                    .font(.system(size: MacType.footnote))
                    .foregroundStyle(AppTheme.mutedText)
            }
            ScrollView {
                Text(entry.diagnostics)
                    .font(.system(size: MacType.footnote, design: .monospaced))
                    .foregroundStyle(AppTheme.text.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 96)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: DesignTokens.Radius.medium).fill(AppTheme.canvas.opacity(0.85)))

            NativeControlMount(make: { NativeCompactTextButton(title: "Copy Diagnostics") }) { button in
                button.onPress = {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.diagnostics, forType: .string)
                }
            }
        }
        .padding(.leading, Self.contentIndent)
    }
}
