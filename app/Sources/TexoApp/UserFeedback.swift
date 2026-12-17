import AppKit
import Combine
import TexoCore
import Foundation
import SwiftUI

/// Feedback is interaction state, never an alternative authority for sessions or connections.
struct FeedbackScope: Hashable {
    var workspace: String? = nil
    var window: UUID? = nil
    var session: String? = nil

    func includes(workspace: String, window: UUID) -> Bool {
        if let owner = self.workspace { return owner == workspace }
        return self.window == nil || self.window == window
    }
}

struct FeedbackItem: Identifiable, Equatable {
    let id: UUID
    let source: String
    let scope: FeedbackScope
    var title: String
    var message: String
    var diagnostics: String
    var occurrences: Int
    var recoveryTitle: String?
}

enum FeedbackText {
    static func isCancellation(_ error: any Error) -> Bool {
        if error is CancellationError { return true }
        let error = error as NSError
        return (error.domain == NSURLErrorDomain && error.code == URLError.cancelled.rawValue)
            || (error.domain == NSCocoaErrorDomain && error.code == CocoaError.Code.userCancelled.rawValue)
    }

    /// Raw service output is only available after an explicit details action.
    /// Redact before storing, displaying or copying it.
    static func diagnostics(_ value: String) -> String {
        var text = String(value.prefix(16_384))
        let patterns = [
            (#"(?im)^(authorization|cookie|set-cookie)\s*[:=][^\r\n]*"#, "$1: [已隐藏]"),
            (#"(?i)("(?:password|passwd|token|api[_-]?key|secret)"\s*:\s*)"[^"]*""#, "$1\"[已隐藏]\""),
            (#"(?i)(authorization\s*[:=]\s*)(?:bearer|basic)\s+[^\s,;]+"#, "$1[已隐藏]"),
            (#"(?i)((?:password|passwd|token|api[_-]?key|secret|cookie|set-cookie)\s*[\"']?\s*[:=]\s*[\"']?)[^\s\"'&,;]+"#, "$1[已隐藏]"),
            (#"(https?://)[^\s/@]+:[^\s/@]+@"#, "$1[已隐藏]@")
        ]
        for (pattern, replacement) in patterns {
            text = text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return text
    }

    static func summary(_ raw: String) -> String {
        let first = raw.components(separatedBy: "：").first ?? raw
        // Short, user-authored Chinese messages can remain useful in the summary.
        guard first.count <= 80, !first.contains("\n"), !first.contains("/"),
              first.range(of: #"[\p{Han}]"#, options: .regularExpression) != nil,
              first.range(of: #"(?i)(token|password|secret|api[_-]?key|cookie|authorization)"#,
                          options: .regularExpression) == nil
        else { return L10n.tr("Operation incomplete. See details.") }
        return first
    }
}

@MainActor
final class FeedbackCenter: ObservableObject {
    @Published private(set) var items: [FeedbackItem] = []
    let changes = PassthroughSubject<FeedbackScope, Never>()
    private var recoveries: [UUID: @MainActor () -> Void] = [:]

    func report(source: String, scope: FeedbackScope, title: String, message: String,
                diagnostics: String, recoveryTitle: String? = nil,
                recovery: (@MainActor () -> Void)? = nil) {
        let details = FeedbackText.diagnostics(diagnostics)
        if let index = items.firstIndex(where: { $0.source == source && $0.scope == scope }) {
            var item = items[index]
            item.title = title; item.message = message; item.diagnostics = details
            item.occurrences += 1; item.recoveryTitle = recoveryTitle
            recoveries[item.id] = recovery
            items[index] = item
        } else {
            let item = FeedbackItem(id: UUID(), source: source, scope: scope, title: title,
                message: message, diagnostics: details, occurrences: 1, recoveryTitle: recoveryTitle)
            recoveries[item.id] = recovery
            items.append(item)
        }
        changes.send(scope)
    }

    func resolve(source: String, scope: FeedbackScope? = nil) {
        let removed = items.filter { $0.source == source && (scope == nil || $0.scope == scope) }
        for item in removed { recoveries.removeValue(forKey: item.id) }
        items.removeAll { $0.source == source && (scope == nil || $0.scope == scope) }
        for scope in Set(removed.map(\.scope)) { changes.send(scope) }
    }

    func recover(_ id: UUID) { recoveries[id]?() }
}

/// A separate projection prevents error traffic from rebuilding sidebar rows or pane decks.
@MainActor
final class FeedbackViewModel: ObservableObject {
    private(set) static var captureCount = 0
    private static let skipEmptyContext = ProcessInfo.processInfo.environment["TEXO_FEEDBACK_EMPTY_CONTEXT"] != "0"
    private let projection: PresentationProjection<[FeedbackItem]>
    private var forwarding: AnyCancellable?
    var items: [FeedbackItem] { projection.value }

    init(model: WorkspaceModel, window: WindowState, session: String? = nil, allWorkspaces: Bool = false) {
        projection = PresentationProjection {
            Self.captureCount &+= 1
            return model.feedback.items.filter {
                let scope = $0.scope
                let orphaned = scope.workspace.map { model.workspaces.index(of: $0) == nil } == true
                let visible = orphaned ? scope.window == window.id
                    : scope.includes(workspace: model.workspaceID(of: window), window: window.id)
                return (visible || allWorkspaces) && (session == nil || scope.session == session)
            }
        }
        // A failure in one row must not schedule a projection pass for every tab.
        projection.observe(model.feedback.changes
            .filter { session == nil || $0.session == session }
            .map { _ in () }.eraseToAnyPublisher())
        // With no pending errors, changing workspace/window/session state can
        // only produce the same empty list. Keep the feedback subscription
        // active: a newly reported error always schedules its own capture.
        // If any error exists, preserve all context invalidations (including
        // errors currently hidden in a different workspace).
        projection.observe(window.objectWillChange
            .filter { !Self.skipEmptyContext || !model.feedback.items.isEmpty }
            .eraseToAnyPublisher())
        projection.observe(model.objectWillChange
            .filter { !Self.skipEmptyContext || !model.feedback.items.isEmpty }
            .eraseToAnyPublisher())
        forwarding = projection.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }
}

struct WorkspaceFeedbackButton: View {
    let center: FeedbackCenter
    private let replacesStatus: Bool
    @StateObject private var presentation: FeedbackViewModel
    @State private var expanded = false
    private static let deferEmptyControls = ProcessInfo.processInfo.environment["TEXO_FEEDBACK_EMPTY_PLACEHOLDER"] != "0"

    init(model: WorkspaceModel, window: WindowState, session: String? = nil, allWorkspaces: Bool = false) {
        center = model.feedback
        replacesStatus = session != nil
        _presentation = StateObject(wrappedValue: FeedbackViewModel(model: model, window: window,
            session: session, allWorkspaces: allWorkspaces))
    }

    var body: some View {
        if Self.deferEmptyControls && presentation.items.isEmpty && !expanded {
            // Keep the status slot stable without building a hidden button and
            // popover for every healthy session. An open popover stays mounted
            // when its error resolves so it can still show the resolved state.
            Color.clear.frame(width: DesignTokens.minimumTarget, height: DesignTokens.minimumTarget)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else {
            control
        }
    }

    private var activeHostMemoryNotice: HostMemoryNotice? {
        guard !replacesStatus else { return nil }
        for item in presentation.items {
            if let notice = HostMemoryNotice.parseFromFeedback(
                source: item.source,
                title: item.title,
                message: item.message,
                diagnostics: item.diagnostics
            ) {
                return notice
            }
        }
        return nil
    }

    private var control: some View {
        Button { expanded = true } label: {
            if let memoryNotice = activeHostMemoryNotice {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: MacType.footnote, weight: .semibold))
                    Text(memoryNotice.pillLabel)
                        .font(.system(size: MacType.caption, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                }
                .foregroundStyle(AppTheme.stateWaiting)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(Capsule().fill(AppTheme.stateWaiting.opacity(0.16)))
                .overlay(Capsule().strokeBorder(AppTheme.stateWaiting.opacity(0.55), lineWidth: 1))
                .fixedSize()
            } else {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(AppTheme.stateWaiting)
                    .frame(width: DesignTokens.minimumTarget, height: DesignTokens.minimumTarget)
                    .background {
                        if replacesStatus { Circle().fill(AppTheme.sidebar) }
                    }
            }
        }
        .buttonStyle(.plain)
        .opacity(presentation.items.isEmpty ? 0 : 1)
        .disabled(presentation.items.isEmpty)
        .allowsHitTesting(!presentation.items.isEmpty)
        .accessibilityHidden(presentation.items.isEmpty)
        .accessibilityLabel(L10n.tr("Issues requiring attention: %lld", presentation.items.count))
        .help(presentation.items.first?.title ?? L10n.tr("No pending issues"))
        .popover(isPresented: $expanded) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack {
                        Text("Needs Attention").font(.headline)
                        Spacer()
                        Button("Close") { expanded = false }
                    }
                    if presentation.items.isEmpty { Text("Related issue resolved") }
                    ForEach(presentation.items) { item in
                        FeedbackDetails(title: item.title, message: item.message,
                            diagnostics: item.diagnostics, occurrences: item.occurrences,
                            recoveryTitle: item.recoveryTitle) { center.recover(item.id) }
                        Divider()
                    }
                }.padding(16)
            }.frame(width: 320).frame(maxHeight: 360)
        }
    }
}

/// Fixed-size local status slot; errors never add a banner above the user's content.
struct LocalFeedbackButton: View {
    let title: String
    let error: String?
    var label: String? = nil
    var recoveryTitle: String? = nil
    var recover: (() -> Void)? = nil
    var secondaryTitle: String? = nil
    var secondaryAction: (() -> Void)? = nil
    @State private var expanded = false

    var body: some View {
        Button { expanded = true } label: {
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.circle")
                if let label { Text(label).font(.caption).lineLimit(1) }
            }
            .foregroundStyle(AppTheme.stateWaiting)
            .frame(width: label == nil ? 24 : 84, height: 24)
        }
        .buttonStyle(.plain)
        .opacity(error == nil ? 0 : 1).disabled(error == nil)
        .allowsHitTesting(error != nil)
        .accessibilityHidden(error == nil)
        .accessibilityLabel(title).help(title)
        .popover(isPresented: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                HStack { Spacer(); Button("Close") { expanded = false } }
                if let error {
                    FeedbackDetails(title: title, message: FeedbackText.summary(error),
                        diagnostics: FeedbackText.diagnostics(error), recoveryTitle: recoveryTitle,
                        recover: recover)
                    if let secondaryTitle, let secondaryAction {
                        Button(secondaryTitle) { secondaryAction(); expanded = false }
                        Text("This only ends the local wait; the message is not retracted. Check the record before sending again.")
                            .font(.caption).foregroundStyle(AppTheme.mutedText)
                    }
                } else { Text("Related issue resolved") }
            }.padding(16).frame(width: 320)
        }
    }
}

struct FeedbackDetails: View {
    let title: String
    let message: String
    let diagnostics: String
    var occurrences = 1
    var recoveryTitle: String? = nil
    var recover: (() -> Void)? = nil
    @State private var showsDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
            Text(message).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if occurrences > 1 { Text(L10n.tr("Occurrences of this issue: %lld", occurrences)).font(.caption).foregroundStyle(AppTheme.mutedText) }
            HStack {
                if let recoveryTitle, let recover { Button(recoveryTitle, action: recover) }
                Button(showsDetails ? "Hide Details" : "View Details") { showsDetails.toggle() }
            }
            if showsDetails {
                ScrollView {
                    Text(diagnostics).font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.frame(maxHeight: 160)
                Button("Copy Diagnostics") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(diagnostics, forType: .string)
                }
            }
        }
    }
}
